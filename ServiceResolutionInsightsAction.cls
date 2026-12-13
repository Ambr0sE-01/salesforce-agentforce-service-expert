public with sharing class ServiceResolutionInsightsAction {

    // Used by the Case Support and Equipment & Product subagents in Service Expert.
    // Read-only. Given a case number, or a product, error code, issue category or symptoms, it returns:
    //   - known product issues,
    //   - similar resolved cases, with the resolutions ranked by how often they were used,
    //     plus first-time-fix rate, average hours and the parts most often replaced,
    //   - approved troubleshooting guides with their ordered steps.
    // The agent uses this evidence to recommend troubleshooting and repair steps.

    @InvocableMethod(
        label='Get Resolution Insights'
        description='Finds what has fixed similar problems before: similar resolved cases ranked by how often each resolution was used, the parts replaced, known product issues, and approved troubleshooting guides with ordered steps. Provide a case number, or a product, error code, issue category or symptoms.'
    )
    public static List<String> getInsights(List<ActionRequest> requests) {
        List<String> results = new List<String>();
        for (ActionRequest req : requests) {
            try {
                results.add(handle(req));
            } catch (Exception e) {
                results.add('Error finding resolution insights: ' + e.getMessage());
            }
        }
        return results;
    }

    private static String handle(ActionRequest req) {
        // 1. Work out the context from the case and/or the values given
        String errorCode = clean(req.errorCode);
        String category = clean(req.issueCategory);
        String symptoms = clean(req.symptoms);
        Id productId = null;
        String productLabel = null;
        Id thisCaseId = null;
        String caseLabel = null;

        String caseTerm = clean(req.caseNumberOrId);
        if (caseTerm != null) {
            Case c = findCase(caseTerm);
            if (c == null) {
                return 'I could not find a case matching "' + caseTerm + '". Ask the user to check the case number.';
            }
            thisCaseId = c.Id;
            caseLabel = c.CaseNumber;
            if (errorCode == null) {
                errorCode = clean(c.Error_Code__c);
            }
            if (category == null) {
                category = clean(c.Issue_Category__c);
            }
            if (symptoms == null) {
                symptoms = clean(c.Subject);
            }
            if (c.AssetId != null && c.Asset.Product2Id != null) {
                productId = c.Asset.Product2Id;
                productLabel = c.Asset.Product2.Name;
            }
        }

        String productTerm = clean(req.productName);
        if (productTerm != null && productId == null) {
            String productPattern = '%' + productTerm + '%';
            List<Product2> products = [
                SELECT Id, Name
                FROM Product2
                WHERE Name LIKE :productPattern OR Model_Number__c LIKE :productPattern
                ORDER BY Name
                LIMIT 5
            ];
            if (!products.isEmpty()) {
                Product2 chosen = products[0];
                for (Product2 p : products) {
                    if (p.Name.equalsIgnoreCase(productTerm)) {
                        chosen = p;
                        break;
                    }
                }
                productId = chosen.Id;
                productLabel = chosen.Name;
            }
        }

        if (errorCode == null && category == null && productId == null && symptoms == null) {
            return 'I need something to search on. Ask the user for a case number, or the product, error code, issue category or symptoms.';
        }

        List<String> lines = new List<String>();
        lines.add('CONTEXT USED: ' + ((caseLabel == null) ? '' : ('Case ' + caseLabel + ' | '))
            + 'Product: ' + ((productLabel == null) ? 'not identified' : productLabel)
            + ' | Error code: ' + ((errorCode == null) ? 'none' : errorCode)
            + ' | Issue category: ' + ((category == null) ? 'none' : category)
            + ' | Symptoms: ' + ((symptoms == null) ? 'none' : symptoms.abbreviate(150)));

        // 2. Known product issues
        List<Product_Issue__c> issues = [
            SELECT Name, Product__r.Name, Severity__c, Status__c, Error_Code__c, Symptoms__c, Root_Cause__c, Recommended_Action__c
            FROM Product_Issue__c
            WHERE Status__c != 'Closed'
              AND ((Error_Code__c != null AND Error_Code__c = :errorCode)
                   OR (Product__c != null AND Product__c = :productId))
            ORDER BY Severity__c DESC
            LIMIT 5
        ];
        lines.add('');
        lines.add('KNOWN PRODUCT ISSUES (' + issues.size() + '):');
        if (issues.isEmpty()) {
            lines.add('  none found');
        }
        for (Product_Issue__c pi : issues) {
            lines.add('  ' + pi.Name + ' | Product: ' + ((pi.Product__r == null) ? 'not set' : pi.Product__r.Name)
                + ' | Severity: ' + nz(pi.Severity__c) + ' | Status: ' + nz(pi.Status__c)
                + ' | Error code: ' + nz(pi.Error_Code__c));
            lines.add('    Symptoms: ' + clip(pi.Symptoms__c, 300));
            lines.add('    Root cause: ' + clip(pi.Root_Cause__c, 300));
            lines.add('    Recommended action: ' + clip(pi.Recommended_Action__c, 300));
        }

        // 3. Similar resolved cases
        Map<Id, Case> similar = new Map<Id, Case>();
        if (errorCode != null) {
            for (Case x : [
                SELECT Id, CaseNumber, Subject, Resolution_Type__c, Resolution_Summary__c
                FROM Case
                WHERE IsClosed = true AND Error_Code__c = :errorCode AND Id != :thisCaseId
                ORDER BY ClosedDate DESC
                LIMIT 50
            ]) {
                similar.put(x.Id, x);
            }
        }
        if (category != null && productId != null) {
            for (Case x : [
                SELECT Id, CaseNumber, Subject, Resolution_Type__c, Resolution_Summary__c
                FROM Case
                WHERE IsClosed = true AND Issue_Category__c = :category AND Asset.Product2Id = :productId AND Id != :thisCaseId
                ORDER BY ClosedDate DESC
                LIMIT 50
            ]) {
                similar.put(x.Id, x);
            }
        } else if (category != null && errorCode == null) {
            for (Case x : [
                SELECT Id, CaseNumber, Subject, Resolution_Type__c, Resolution_Summary__c
                FROM Case
                WHERE IsClosed = true AND Issue_Category__c = :category AND Id != :thisCaseId
                ORDER BY ClosedDate DESC
                LIMIT 50
            ]) {
                similar.put(x.Id, x);
            }
        }
        if (similar.isEmpty() && symptoms != null) {
            for (String keyword : keywordsFrom(symptoms)) {
                String keywordPattern = '%' + keyword + '%';
                for (Case x : [
                    SELECT Id, CaseNumber, Subject, Resolution_Type__c, Resolution_Summary__c
                    FROM Case
                    WHERE IsClosed = true AND Subject LIKE :keywordPattern AND Id != :thisCaseId
                    ORDER BY ClosedDate DESC
                    LIMIT 20
                ]) {
                    similar.put(x.Id, x);
                }
            }
        }

        lines.add('');
        lines.add('SIMILAR RESOLVED CASES: ' + similar.size() + ' found.');

        if (!similar.isEmpty()) {
            // Group by resolution type
            Map<String, Bucket> buckets = new Map<String, Bucket>();
            Map<Id, String> labelByCase = new Map<Id, String>();
            for (Case x : similar.values()) {
                String label = String.isBlank(x.Resolution_Type__c) ? 'Not recorded' : x.Resolution_Type__c;
                if (!buckets.containsKey(label)) {
                    Bucket created = new Bucket();
                    created.label = label;
                    buckets.put(label, created);
                }
                buckets.get(label).cases.add(x);
                labelByCase.put(x.Id, label);
            }

            // First-time-fix and hours from the related work orders
            for (WorkOrder wo : [
                SELECT CaseId, First_Time_Fix__c, Hours_Spent__c
                FROM WorkOrder
                WHERE CaseId IN :similar.keySet()
            ]) {
                String label = labelByCase.get(wo.CaseId);
                if (label == null) {
                    continue;
                }
                Bucket b = buckets.get(label);
                b.orders++;
                if (wo.First_Time_Fix__c) {
                    b.firstFix++;
                }
                if (wo.Hours_Spent__c != null) {
                    b.hours += wo.Hours_Spent__c;
                    b.hoursCount++;
                }
            }

            List<Bucket> ranked = buckets.values();
            ranked.sort();
            Integer total = similar.size();
            lines.add('MOST COMMON RESOLUTIONS (most frequent first):');
            Integer position = 0;
            for (Bucket b : ranked) {
                position++;
                if (position > 5) {
                    break;
                }
                Decimal pct = 100.0 * b.cases.size() / total;
                String line = '  ' + position + '. ' + b.label + ': ' + b.cases.size() + ' of ' + total
                    + ' similar cases (' + pct.setScale(0) + '%)';
                if (b.orders > 0) {
                    line += ' | first-time fix ' + b.firstFix + ' of ' + b.orders + ' work orders';
                }
                if (b.hoursCount > 0) {
                    line += ' | average ' + (b.hours / b.hoursCount).setScale(1) + ' hours';
                }
                lines.add(line);
                Integer shown = 0;
                for (Case x : b.cases) {
                    if (shown >= 3) {
                        break;
                    }
                    if (String.isNotBlank(x.Resolution_Summary__c)) {
                        lines.add('     Case ' + x.CaseNumber + ': ' + clip(x.Resolution_Summary__c, 250));
                        shown++;
                    }
                }
            }

            // Parts most often replaced
            Map<String, Integer> partCounts = new Map<String, Integer>();
            for (Part_Usage_History__c p : [
                SELECT Spare_Part__r.Name, Spare_Part__r.Part_Number__c, Work_Order__r.CaseId
                FROM Part_Usage_History__c
                WHERE Work_Order__r.CaseId IN :similar.keySet()
            ]) {
                String partName = 'unknown part';
                if (p.Spare_Part__r != null) {
                    partName = p.Spare_Part__r.Name
                        + ((p.Spare_Part__r.Part_Number__c == null) ? '' : (' [' + p.Spare_Part__r.Part_Number__c + ']'));
                }
                partCounts.put(partName, (partCounts.containsKey(partName) ? partCounts.get(partName) : 0) + 1);
            }
            List<Ranked> parts = new List<Ranked>();
            for (String name : partCounts.keySet()) {
                Ranked r = new Ranked();
                r.label = name;
                r.score = partCounts.get(name);
                parts.add(r);
            }
            parts.sort();
            lines.add('PARTS MOST OFTEN REPLACED IN THESE REPAIRS:');
            if (parts.isEmpty()) {
                lines.add('  none recorded');
            }
            Integer partPosition = 0;
            for (Ranked r : parts) {
                partPosition++;
                if (partPosition > 5) {
                    break;
                }
                lines.add('  ' + r.label + ': used in ' + r.score + ' repairs');
            }
        }

        // 4. Approved troubleshooting guides and their steps
        List<Ranked> guideRanking = new List<Ranked>();
        if (errorCode != null || productId != null) {
            for (Troubleshooting_Guide__c g : [
                SELECT Id, Name, Error_Code__c, Issue_Category__c, Symptoms__c, Product__c, Product__r.Name
                FROM Troubleshooting_Guide__c
                WHERE Status__c = 'Published'
                  AND ((Error_Code__c != null AND Error_Code__c = :errorCode)
                       OR (Product__c != null AND Product__c = :productId
                           AND (Issue_Category__c = :category OR Error_Code__c = null)))
                LIMIT 10
            ]) {
                Ranked r = new Ranked();
                r.recordId = g.Id;
                r.score = 0;
                if (errorCode != null && g.Error_Code__c == errorCode) {
                    r.score += 4;
                }
                if (productId != null && g.Product__c == productId) {
                    r.score += 2;
                }
                if (category != null && g.Issue_Category__c == category) {
                    r.score += 1;
                }
                r.label = g.Name + ' | Product: ' + ((g.Product__r == null) ? 'any' : g.Product__r.Name)
                    + ' | Error code: ' + nz(g.Error_Code__c)
                    + ' | Category: ' + nz(g.Issue_Category__c)
                    + ' | Applies to: ' + clip(g.Symptoms__c, 200);
                guideRanking.add(r);
            }
        }
        guideRanking.sort();
        Set<Id> guideIds = new Set<Id>();
        for (Ranked r : guideRanking) {
            if (guideIds.size() < 3) {
                guideIds.add(r.recordId);
            }
        }
        Map<Id, List<Troubleshooting_Step__c>> stepsByGuide = new Map<Id, List<Troubleshooting_Step__c>>();
        if (!guideIds.isEmpty()) {
            for (Troubleshooting_Step__c s : [
                SELECT Troubleshooting_Guide__c, Step_Number__c, Step_Type__c, Instruction__c, Expected_Result__c
                FROM Troubleshooting_Step__c
                WHERE Troubleshooting_Guide__c IN :guideIds
                ORDER BY Troubleshooting_Guide__c, Step_Number__c
            ]) {
                if (!stepsByGuide.containsKey(s.Troubleshooting_Guide__c)) {
                    stepsByGuide.put(s.Troubleshooting_Guide__c, new List<Troubleshooting_Step__c>());
                }
                stepsByGuide.get(s.Troubleshooting_Guide__c).add(s);
            }
        }
        lines.add('');
        lines.add('APPROVED TROUBLESHOOTING GUIDES (' + guideIds.size() + '):');
        if (guideIds.isEmpty()) {
            lines.add('  none found for this product, error code or category');
        }
        for (Ranked r : guideRanking) {
            if (!guideIds.contains(r.recordId)) {
                continue;
            }
            lines.add('  GUIDE: ' + r.label);
            List<Troubleshooting_Step__c> steps = stepsByGuide.get(r.recordId);
            if (steps == null || steps.isEmpty()) {
                lines.add('    no steps recorded');
                continue;
            }
            for (Troubleshooting_Step__c s : steps) {
                lines.add('    Step ' + ((s.Step_Number__c == null) ? '?' : String.valueOf(s.Step_Number__c.setScale(0)))
                    + ' [' + nz(s.Step_Type__c) + ']: ' + clip(s.Instruction__c, 400)
                    + ' | Expected result: ' + nz(s.Expected_Result__c));
            }
        }

        if (issues.isEmpty() && similar.isEmpty() && guideIds.isEmpty()) {
            lines.add('');
            lines.add('NOTE: no known issues, similar resolved cases or approved guides were found. Any advice would not be backed by your records.');
        }

        return String.join(lines, '\n');
    }

    // ---------- Helpers ----------

    private static Case findCase(String term) {
        List<Case> found = new List<Case>();
        Boolean looksLikeId = (term.length() == 15 || term.length() == 18) && term.startsWith('500');
        if (looksLikeId) {
            try {
                Id parsed = Id.valueOf(term);
                found = [
                    SELECT Id, CaseNumber, Subject, Error_Code__c, Issue_Category__c, AssetId, Asset.Product2Id, Asset.Product2.Name
                    FROM Case
                    WHERE Id = :parsed
                    LIMIT 1
                ];
            } catch (Exception e) {
                // not a valid ID, fall through to the case number search
            }
        }
        if (found.isEmpty()) {
            String digits = term.replaceAll('[^0-9]', '');
            if (String.isNotBlank(digits) && digits.length() <= 15) {
                String pattern = '%' + digits;
                for (Case m : [
                    SELECT Id, CaseNumber, Subject, Error_Code__c, Issue_Category__c, AssetId, Asset.Product2Id, Asset.Product2.Name
                    FROM Case
                    WHERE CaseNumber LIKE :pattern
                    ORDER BY CreatedDate DESC
                    LIMIT 5
                ]) {
                    if (Long.valueOf(m.CaseNumber) == Long.valueOf(digits)) {
                        return m;
                    }
                }
            }
        }
        return found.isEmpty() ? null : found[0];
    }

    private static List<String> keywordsFrom(String text) {
        Set<String> stopWords = new Set<String>{ 'machine', 'error', 'issue', 'problem', 'after', 'before', 'about', 'there', 'their', 'which', 'would' };
        List<String> out = new List<String>();
        for (String word : text.toLowerCase().replaceAll('[^a-z0-9 ]', ' ').split(' ')) {
            if (word.length() >= 5 && !stopWords.contains(word) && !out.contains(word)) {
                out.add(word);
            }
            if (out.size() >= 3) {
                break;
            }
        }
        return out;
    }

    private static String clean(String value) {
        return String.isBlank(value) ? null : value.trim();
    }

    private static String nz(String value) {
        return String.isBlank(value) ? 'not set' : value;
    }

    private static String clip(String value, Integer maxLength) {
        if (String.isBlank(value)) {
            return 'none';
        }
        return value.replace('\n', ' ').replace('\r', ' ').abbreviate(maxLength);
    }

    public class Bucket implements Comparable {
        public String label;
        public List<Case> cases = new List<Case>();
        public Integer orders = 0;
        public Integer firstFix = 0;
        public Decimal hours = 0;
        public Integer hoursCount = 0;

        // Most frequent resolution first
        public Integer compareTo(Object other) {
            Bucket o = (Bucket) other;
            if (cases.size() > o.cases.size()) {
                return -1;
            }
            if (cases.size() < o.cases.size()) {
                return 1;
            }
            return 0;
        }
    }

    public class Ranked implements Comparable {
        public String label;
        public Integer score = 0;
        public Id recordId;

        // Highest score first
        public Integer compareTo(Object other) {
            Ranked o = (Ranked) other;
            if (score > o.score) {
                return -1;
            }
            if (score < o.score) {
                return 1;
            }
            return 0;
        }
    }

    public class ActionRequest {
        @InvocableVariable(label='Case Number or ID' required=false description='Optional. The case number or Salesforce ID. When given, the product, error code and issue category are taken from the case.')
        public String caseNumberOrId;

        @InvocableVariable(label='Product Name' required=false description='Optional. The product or model name, for example when no case is involved.')
        public String productName;

        @InvocableVariable(label='Error Code' required=false description='Optional. The error code shown by the machine, for example E-204.')
        public String errorCode;

        @InvocableVariable(label='Issue Category' required=false description='Optional. One of Hydraulic, Electrical, Mechanical, Software, Calibration or Other.')
        public String issueCategory;

        @InvocableVariable(label='Symptoms' required=false description='Optional. A short description of what the machine is doing, used to find similar cases when there is no error code.')
        public String symptoms;
    }
}

public with sharing class ServiceInsightsAction {

    // Used by the Service Insights subagent in Service Expert.
    // Read-only. Looks across many cases (optionally for one product, over a time window) and returns
    // counts and rates computed in code, in three groups chosen by the focus input:
    //   trends          : volume, open versus closed, escalations, resolution time, top issues,
    //                     resolution types, repeat failures
    //   product_issues  : error codes ranked by an attention score, with the known issue (if any),
    //                     claims, and which codes look like candidates for engineering review
    //   improvements    : repair effectiveness (first-time fix, hours), spare part use versus stock,
    //                     technician view, open case age
    // The agent explains the numbers. The numbers themselves are never guessed by the AI.

    @InvocableMethod(
        label='Get Service Insights'
        description='Analyzes service cases across many records: trends, recurring failures, escalation drivers, resolution times, product issue candidates, repair effectiveness, spare part use against stock and technician view. Optionally limit to one product and a number of months, and choose a focus: trends, product_issues, improvements or all.'
    )
    public static List<String> insights(List<ActionRequest> requests) {
        List<String> results = new List<String>();
        for (ActionRequest req : requests) {
            try {
                results.add(handle(req));
            } catch (Exception e) {
                results.add('Error building the insights: ' + e.getMessage());
            }
        }
        return results;
    }

    private static String handle(ActionRequest req) {
        // 1. Settings
        String focus = (clean(req.focus) == null) ? 'all' : clean(req.focus).toLowerCase();
        Boolean showTrends = (focus == 'all' || focus == 'trends');
        Boolean showIssues = (focus == 'all' || focus == 'product_issues');
        Boolean showImprove = (focus == 'all' || focus == 'improvements');
        if (!showTrends && !showIssues && !showImprove) {
            showTrends = true;
            showIssues = true;
            showImprove = true;
        }

        Integer months = 12;
        if (clean(req.months) != null) {
            try {
                months = Integer.valueOf(clean(req.months).replaceAll('[^0-9]', ''));
            } catch (Exception e) {
                months = 12;
            }
        }
        if (months < 1) {
            months = 1;
        }
        if (months > 36) {
            months = 36;
        }
        Date sinceDate = Date.today().addMonths(-months);
        Datetime since = Datetime.newInstance(sinceDate.year(), sinceDate.month(), sinceDate.day());

        Id productId = null;
        String productLabel = 'all products';
        String productTerm = clean(req.productName);
        if (productTerm != null) {
            String productPattern = '%' + productTerm + '%';
            List<Product2> products = [
                SELECT Id, Name
                FROM Product2
                WHERE Is_Spare_Part__c = false AND (Name LIKE :productPattern OR Model_Number__c LIKE :productPattern)
                ORDER BY Name
                LIMIT 5
            ];
            if (products.isEmpty()) {
                return 'I could not find a product matching "' + productTerm + '". Ask the user for the product name or model number, or analyze all products.';
            }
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

        // 2. The cases to analyze
        List<Case> cases;
        if (productId == null) {
            cases = [
                SELECT Id, CaseNumber, Status, IsClosed, IsEscalated, CreatedDate, ClosedDate,
                       Error_Code__c, Issue_Category__c, Resolution_Type__c, AssetId, Product_Issue__c
                FROM Case
                WHERE CreatedDate >= :since
                LIMIT 2000
            ];
        } else {
            cases = [
                SELECT Id, CaseNumber, Status, IsClosed, IsEscalated, CreatedDate, ClosedDate,
                       Error_Code__c, Issue_Category__c, Resolution_Type__c, AssetId, Product_Issue__c
                FROM Case
                WHERE CreatedDate >= :since AND Asset.Product2Id = :productId
                LIMIT 2000
            ];
        }
        if (cases.isEmpty()) {
            return 'No cases were found for ' + productLabel + ' in the last ' + months + ' months, so there is nothing to analyze.';
        }

        // 3. Count things in the cases
        Integer open = 0;
        Integer escalated = 0;
        Integer closedWithDates = 0;
        Decimal totalDaysToClose = 0;
        Decimal totalOpenAgeDays = 0;
        Datetime nowTime = System.now();
        Map<String, Integer> byCategory = new Map<String, Integer>();
        Map<String, Integer> byCode = new Map<String, Integer>();
        Map<String, Integer> byMonth = new Map<String, Integer>();
        Map<String, Integer> byResolution = new Map<String, Integer>();
        Map<String, Integer> escalatedByCode = new Map<String, Integer>();
        Map<Id, String> resolutionByCase = new Map<Id, String>();
        Map<String, CodeStat> codeStats = new Map<String, CodeStat>();
        Set<Id> caseIds = new Set<Id>();
        Set<Id> machines = new Set<Id>();

        for (Case c : cases) {
            caseIds.add(c.Id);
            if (c.AssetId != null) {
                machines.add(c.AssetId);
            }
            if (!c.IsClosed) {
                open++;
                totalOpenAgeDays += daysBetween(c.CreatedDate, nowTime);
            }
            if (c.IsEscalated) {
                escalated++;
            }
            if (c.IsClosed && c.ClosedDate != null) {
                closedWithDates++;
                totalDaysToClose += daysBetween(c.CreatedDate, c.ClosedDate);
            }
            String category = String.isBlank(c.Issue_Category__c) ? 'No category' : c.Issue_Category__c;
            String code = String.isBlank(c.Error_Code__c) ? null : c.Error_Code__c;
            inc(byCategory, category);
            inc(byMonth, String.valueOf(c.CreatedDate.year()) + '-' + ('0' + c.CreatedDate.month()).right(2));
            if (code != null) {
                inc(byCode, code);
                if (c.IsEscalated) {
                    inc(escalatedByCode, code);
                }
                CodeStat stat = codeStats.get(code);
                if (stat == null) {
                    stat = new CodeStat();
                    stat.code = code;
                    codeStats.put(code, stat);
                }
                stat.cases++;
                if (c.AssetId != null) {
                    Integer seen = stat.assetCounts.containsKey(c.AssetId) ? stat.assetCounts.get(c.AssetId) : 0;
                    stat.assetCounts.put(c.AssetId, seen + 1);
                }
                if (c.Product_Issue__c != null) {
                    stat.linkedCases++;
                }
            }
            if (c.IsClosed) {
                String resolution = String.isBlank(c.Resolution_Type__c) ? 'Not recorded' : c.Resolution_Type__c;
                inc(byResolution, resolution);
                resolutionByCase.put(c.Id, resolution);
            }
        }

        Integer repeatMachines = 0;
        for (CodeStat stat : codeStats.values()) {
            for (Integer n : stat.assetCounts.values()) {
                if (n >= 2) {
                    stat.repeatMachines++;
                }
            }
            repeatMachines += stat.repeatMachines;
        }

        // 4. Work orders, parts, claims and known issues for those cases
        Map<String, Integer> woByRes = new Map<String, Integer>();
        Map<String, Integer> ftfByRes = new Map<String, Integer>();
        Map<String, Decimal> hoursByRes = new Map<String, Decimal>();
        Map<String, Integer> hoursCountByRes = new Map<String, Integer>();
        Map<String, Integer> woByTech = new Map<String, Integer>();
        Map<String, Integer> ftfByTech = new Map<String, Integer>();
        Integer totalWo = 0;
        Integer totalFtf = 0;
        for (WorkOrder wo : [
            SELECT CaseId, First_Time_Fix__c, Hours_Spent__c, Owner.Name
            FROM WorkOrder
            WHERE CaseId IN :caseIds
            LIMIT 2000
        ]) {
            totalWo++;
            String res = resolutionByCase.containsKey(wo.CaseId) ? resolutionByCase.get(wo.CaseId) : 'Case still open';
            inc(woByRes, res);
            if (wo.First_Time_Fix__c) {
                totalFtf++;
                inc(ftfByRes, res);
            }
            if (wo.Hours_Spent__c != null) {
                hoursByRes.put(res, (hoursByRes.containsKey(res) ? hoursByRes.get(res) : 0) + wo.Hours_Spent__c);
                inc(hoursCountByRes, res);
            }
            String tech = (wo.Owner == null) ? 'Unknown' : wo.Owner.Name;
            inc(woByTech, tech);
            if (wo.First_Time_Fix__c) {
                inc(ftfByTech, tech);
            }
        }

        Map<Id, Integer> useByPart = new Map<Id, Integer>();
        Map<Id, String> nameByPart = new Map<Id, String>();
        for (Part_Usage_History__c u : [
            SELECT Spare_Part__c, Spare_Part__r.Name, Spare_Part__r.Part_Number__c
            FROM Part_Usage_History__c
            WHERE Work_Order__r.CaseId IN :caseIds AND Spare_Part__c != null
            LIMIT 2000
        ]) {
            useByPart.put(u.Spare_Part__c, (useByPart.containsKey(u.Spare_Part__c) ? useByPart.get(u.Spare_Part__c) : 0) + 1);
            nameByPart.put(u.Spare_Part__c, u.Spare_Part__r.Name
                + ((u.Spare_Part__r.Part_Number__c == null) ? '' : (' [' + u.Spare_Part__r.Part_Number__c + ']')));
        }

        Map<Id, Decimal> stockByPart = new Map<Id, Decimal>();
        Set<Id> lowStockParts = new Set<Id>();
        if (!useByPart.isEmpty()) {
            Set<Id> partIds = useByPart.keySet();
            for (Inventory__c inv : [
                SELECT Product__c, Quantity_On_Hand__c, Reorder_Level__c
                FROM Inventory__c
                WHERE Product__c IN :partIds
            ]) {
                Decimal qty = (inv.Quantity_On_Hand__c == null) ? 0 : inv.Quantity_On_Hand__c;
                stockByPart.put(inv.Product__c, (stockByPart.containsKey(inv.Product__c) ? stockByPart.get(inv.Product__c) : 0) + qty);
                if (inv.Reorder_Level__c != null && qty <= inv.Reorder_Level__c) {
                    lowStockParts.add(inv.Product__c);
                }
            }
        }

        Map<String, Integer> claimsByCode = new Map<String, Integer>();
        Map<String, Integer> rejectedByCode = new Map<String, Integer>();
        Map<String, Decimal> approvedAmountByCode = new Map<String, Decimal>();
        for (Warranty_Claim__c claim : [
            SELECT Status__c, Claim_Amount__c, Case__r.Error_Code__c
            FROM Warranty_Claim__c
            WHERE Case__c IN :caseIds
            LIMIT 2000
        ]) {
            String code = (claim.Case__r == null || String.isBlank(claim.Case__r.Error_Code__c)) ? null : claim.Case__r.Error_Code__c;
            if (code == null) {
                continue;
            }
            inc(claimsByCode, code);
            if (claim.Status__c == 'Rejected') {
                inc(rejectedByCode, code);
            }
            if ((claim.Status__c == 'Approved' || claim.Status__c == 'Paid') && claim.Claim_Amount__c != null) {
                approvedAmountByCode.put(code, (approvedAmountByCode.containsKey(code) ? approvedAmountByCode.get(code) : 0) + claim.Claim_Amount__c);
            }
        }

        Map<String, Product_Issue__c> issueByCode = new Map<String, Product_Issue__c>();
        for (Product_Issue__c issue : [
            SELECT Name, Status__c, Severity__c, Error_Code__c, Product__r.Name
            FROM Product_Issue__c
            WHERE Status__c != 'Closed' AND Error_Code__c != null
            LIMIT 200
        ]) {
            issueByCode.put(issue.Error_Code__c, issue);
        }

        // 5. Build the answer
        List<String> lines = new List<String>();
        lines.add('SCOPE: ' + productLabel + ' | cases opened in the last ' + months + ' months | ' + cases.size()
            + ' cases on ' + machines.size() + ' machines');
        lines.add('');

        if (showTrends) {
            lines.add('TRENDS');
            lines.add('  Volume: ' + cases.size() + ' cases, ' + open + ' open, ' + (cases.size() - open) + ' closed.');
            lines.add('  Escalations: ' + escalated + ' of ' + cases.size() + ' cases (' + pct(escalated, cases.size()) + '%).');
            lines.add('  Resolution time: ' + ((closedWithDates == 0) ? 'no closed cases with dates'
                : ('average ' + (totalDaysToClose / closedWithDates).setScale(1) + ' days over ' + closedWithDates + ' closed cases')) + '.');
            lines.add('  Open case age: ' + ((open == 0) ? 'no open cases'
                : ('average ' + (totalOpenAgeDays / open).setScale(1) + ' days over ' + open + ' open cases')) + '.');
            lines.add('  Cases opened by month: ' + joinSorted(byMonth) + '.');
            lines.add('  By issue category: ' + topText(byCategory, 6) + '.');
            lines.add('  By error code: ' + topText(byCode, 6) + '.');
            lines.add('  Escalations by error code (what drives escalation): '
                + (escalatedByCode.isEmpty() ? 'none' : topText(escalatedByCode, 5)) + '.');
            lines.add('  How closed cases were resolved: ' + (byResolution.isEmpty() ? 'no closed cases' : topText(byResolution, 6)) + '.');
            lines.add('  Repeat failures: ' + repeatMachines + ' machine and error code combinations with the same error more than once.');
            for (CodeStat stat : sortedStats(codeStats.values())) {
                if (stat.repeatMachines > 0) {
                    lines.add('    ' + stat.code + ': ' + stat.repeatMachines + ' machines had it more than once.');
                }
            }
            lines.add('');
        }

        if (showIssues) {
            lines.add('PRODUCT ISSUE CANDIDATES (error codes ranked by an attention score = cases + 2 x repeat machines + machines affected)');
            List<CodeStat> ranked = sortedStats(codeStats.values());
            if (ranked.isEmpty()) {
                lines.add('  no error codes are recorded on these cases.');
            }
            Integer shown = 0;
            for (CodeStat stat : ranked) {
                if (shown >= 6) {
                    break;
                }
                shown++;
                Product_Issue__c known = issueByCode.get(stat.code);
                Integer claimCount = claimsByCode.containsKey(stat.code) ? claimsByCode.get(stat.code) : 0;
                Integer rejected = rejectedByCode.containsKey(stat.code) ? rejectedByCode.get(stat.code) : 0;
                Decimal approved = approvedAmountByCode.containsKey(stat.code) ? approvedAmountByCode.get(stat.code) : 0;
                lines.add('  ' + shown + '. ' + stat.code + ': score ' + stat.score() + ' | ' + stat.cases + ' cases on '
                    + stat.assetCounts.size() + ' machines | ' + stat.repeatMachines + ' repeat machines | '
                    + claimCount + ' warranty claims (' + rejected + ' rejected, $' + approved.setScale(2) + ' approved)');
                if (known == null) {
                    lines.add('     Known issue: NONE RECORDED. ' + ((stat.cases >= 2) ? 'This looks like a candidate for a new known issue and engineering review.' : 'Too few cases to call it a pattern yet.'));
                } else {
                    lines.add('     Known issue: ' + known.Name + ' | Status: ' + nz(known.Status__c) + ' | Severity: ' + nz(known.Severity__c)
                        + ((stat.cases >= 3 && (known.Status__c == 'Open' || known.Status__c == 'Under Investigation'))
                            ? ' | Many cases but the issue is still not fixed: candidate for engineering review.' : ''));
                }
            }
            lines.add('');
        }

        if (showImprove) {
            lines.add('IMPROVEMENT INSIGHTS');
            lines.add('  Repair effectiveness by how the case was resolved (work orders on these cases): '
                + totalWo + ' work orders, first-time fix on ' + totalFtf + ' (' + pct(totalFtf, totalWo) + '%).');
            for (Pair p : sortedPairs(woByRes)) {
                Integer ftf = ftfByRes.containsKey(p.key) ? ftfByRes.get(p.key) : 0;
                Integer hourCount = hoursCountByRes.containsKey(p.key) ? hoursCountByRes.get(p.key) : 0;
                lines.add('    ' + p.key + ': ' + p.value + ' work orders, first-time fix ' + ftf + ' (' + pct(ftf, p.value) + '%)'
                    + ((hourCount == 0) ? '' : (', average ' + (hoursByRes.get(p.key) / hourCount).setScale(1) + ' hours')));
            }
            lines.add('  Spare part use against stock:');
            if (useByPart.isEmpty()) {
                lines.add('    no parts were used on these cases.');
            }
            List<Pair> partPairs = new List<Pair>();
            for (Id partId : useByPart.keySet()) {
                Pair pp = new Pair();
                pp.key = nameByPart.get(partId);
                pp.value = useByPart.get(partId);
                pp.recordId = partId;
                partPairs.add(pp);
            }
            partPairs.sort();
            Integer partShown = 0;
            for (Pair pp : partPairs) {
                if (partShown >= 6) {
                    break;
                }
                partShown++;
                Decimal stock = stockByPart.containsKey(pp.recordId) ? stockByPart.get(pp.recordId) : null;
                lines.add('    ' + pp.key + ': used ' + pp.value + ' times | stock ' + ((stock == null) ? 'not recorded' : String.valueOf(stock.setScale(0)))
                    + (lowStockParts.contains(pp.recordId) ? ' | AT OR BELOW REORDER LEVEL at some locations' : ''));
            }
            lines.add('  Technician view (work order owners):');
            if (woByTech.size() <= 1) {
                lines.add('    only ' + woByTech.size() + ' technician or owner appears in the data, so technician performance cannot be compared.');
            }
            for (Pair tp : sortedPairs(woByTech)) {
                Integer ftf = ftfByTech.containsKey(tp.key) ? ftfByTech.get(tp.key) : 0;
                lines.add('    ' + tp.key + ': ' + tp.value + ' work orders, first-time fix ' + pct(ftf, tp.value) + '%');
            }
            lines.add('  Customer service metrics: escalation rate ' + pct(escalated, cases.size()) + '%, '
                + ((closedWithDates == 0) ? 'no closed cases with dates' : ('average resolution ' + (totalDaysToClose / closedWithDates).setScale(1) + ' days'))
                + ', ' + open + ' open cases.');
            lines.add('');
        }

        lines.add('DATA NOTES: figures cover only cases opened in this window. Results depend on error codes, issue categories and resolution types being filled in, and small samples should not be over-read.');
        return String.join(lines, '\n');
    }

    // ---------- Helpers ----------

    private static void inc(Map<String, Integer> counts, String key) {
        counts.put(key, (counts.containsKey(key) ? counts.get(key) : 0) + 1);
    }

    private static Decimal daysBetween(Datetime fromTime, Datetime toTime) {
        return Decimal.valueOf(toTime.getTime() - fromTime.getTime()) / 86400000;
    }

    private static String pct(Integer part, Integer total) {
        if (total == null || total == 0) {
            return '0';
        }
        return String.valueOf((100.0 * part / total).setScale(0));
    }

    private static List<Pair> sortedPairs(Map<String, Integer> counts) {
        List<Pair> pairs = new List<Pair>();
        for (String key : counts.keySet()) {
            Pair p = new Pair();
            p.key = key;
            p.value = counts.get(key);
            pairs.add(p);
        }
        pairs.sort();
        return pairs;
    }

    private static String topText(Map<String, Integer> counts, Integer limitCount) {
        List<String> parts = new List<String>();
        for (Pair p : sortedPairs(counts)) {
            if (parts.size() < limitCount) {
                parts.add(p.key + ' ' + p.value);
            }
        }
        return parts.isEmpty() ? 'none' : String.join(parts, ', ');
    }

    private static String joinSorted(Map<String, Integer> counts) {
        List<String> keys = new List<String>(counts.keySet());
        keys.sort();
        List<String> parts = new List<String>();
        for (String key : keys) {
            parts.add(key + ' ' + counts.get(key));
        }
        return parts.isEmpty() ? 'none' : String.join(parts, ', ');
    }

    private static List<CodeStat> sortedStats(List<CodeStat> stats) {
        List<CodeStat> copy = new List<CodeStat>(stats);
        copy.sort();
        return copy;
    }

    private static String clean(String value) {
        return String.isBlank(value) ? null : value.trim();
    }

    private static String nz(String value) {
        return String.isBlank(value) ? 'not set' : value;
    }

    public class Pair implements Comparable {
        public String key;
        public Integer value;
        public Id recordId;

        // Highest count first
        public Integer compareTo(Object other) {
            Pair o = (Pair) other;
            if (value > o.value) {
                return -1;
            }
            if (value < o.value) {
                return 1;
            }
            return 0;
        }
    }

    public class CodeStat implements Comparable {
        public String code;
        public Integer cases = 0;
        public Integer linkedCases = 0;
        public Integer repeatMachines = 0;
        public Map<Id, Integer> assetCounts = new Map<Id, Integer>();

        public Integer score() {
            return cases + (2 * repeatMachines) + assetCounts.size();
        }

        // Highest attention score first
        public Integer compareTo(Object other) {
            CodeStat o = (CodeStat) other;
            if (score() > o.score()) {
                return -1;
            }
            if (score() < o.score()) {
                return 1;
            }
            return 0;
        }
    }

    public class ActionRequest {
        @InvocableVariable(label='Product Name' required=false description='Optional. Limit the analysis to one machine product or model. Leave empty to analyze all products.')
        public String productName;

        @InvocableVariable(label='Months' required=false description='Optional. How many months back to look, from 1 to 36. Defaults to 12.')
        public String months;

        @InvocableVariable(label='Focus' required=false description='Optional. trends, product_issues, improvements or all. Use trends to analyze cases, product_issues to find recurring product problems, improvements for improvement recommendations. Defaults to all.')
        public String focus;
    }
}

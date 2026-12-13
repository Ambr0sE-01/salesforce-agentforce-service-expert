public with sharing class ServicePartsRecommendationAction {

    // Used by the Spare Parts subagent in Service Expert.
    // Read-only. Recommends replacement parts for a problem by looking at:
    //   - which parts fixed similar resolved cases (the evidence, ranked by how often),
    //   - whether each part is compatible with the machine model,
    //   - stock availability by location, reorder status and lead time,
    //   - whether the part appears in the machine's installed components,
    //   - whether the part was already replaced on this machine,
    //   - the machine's warranty status.
    // If there is no repair evidence it lists the compatible catalog parts instead, clearly marked as unranked.

    @InvocableMethod(
        label='Get Parts Recommendation'
        description='Recommends spare parts for a problem. Ranks parts by how often they fixed similar resolved cases, and checks compatibility with the machine model, stock availability and lead time, installed components, previous replacements on the machine and warranty status. Provide a case number, or a machine, or a product with an error code.'
    )
    public static List<String> recommend(List<ActionRequest> requests) {
        List<String> results = new List<String>();
        for (ActionRequest req : requests) {
            try {
                results.add(handle(req));
            } catch (Exception e) {
                results.add('Error recommending parts: ' + e.getMessage());
            }
        }
        return results;
    }

    private static String handle(ActionRequest req) {
        // 1. Work out the context
        String errorCode = clean(req.errorCode);
        String category = clean(req.issueCategory);
        Id thisCaseId = null;
        String caseLabel = null;
        Asset machine = null;
        Id productId = null;
        String productLabel = null;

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
            if (c.AssetId != null) {
                machine = loadAsset(c.AssetId);
            }
        }

        String assetTerm = clean(req.assetNameOrSerial);
        if (machine == null && assetTerm != null) {
            AssetLookup lookup = findAsset(assetTerm);
            if (lookup.message != null) {
                return lookup.message;
            }
            machine = loadAsset(lookup.assetId);
        }
        if (machine != null && machine.Product2Id != null) {
            productId = machine.Product2Id;
            productLabel = machine.Product2.Name;
        }

        String productTerm = clean(req.productName);
        if (productId == null && productTerm != null) {
            String productPattern = '%' + productTerm + '%';
            List<Product2> products = [
                SELECT Id, Name
                FROM Product2
                WHERE Is_Spare_Part__c = false AND (Name LIKE :productPattern OR Model_Number__c LIKE :productPattern)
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

        if (errorCode == null && category == null && productId == null) {
            return 'I need something to work with. Ask the user for a case number, or the machine, or the product and error code.';
        }

        List<String> lines = new List<String>();
        lines.add('CONTEXT USED: ' + ((caseLabel == null) ? '' : ('Case ' + caseLabel + ' | '))
            + 'Machine: ' + ((machine == null) ? 'not identified' : machine.Name)
            + ' | Product: ' + ((productLabel == null) ? 'not identified' : productLabel)
            + ' | Error code: ' + ((errorCode == null) ? 'none' : errorCode)
            + ' | Issue category: ' + ((category == null) ? 'none' : category));
        if (machine != null) {
            lines.add(warrantyText(machine.Warranty_End_Date__c)
                + ' | Purchased: ' + ((machine.PurchaseDate == null) ? 'not set' : String.valueOf(machine.PurchaseDate))
                + ' | Installed: ' + ((machine.InstallDate == null) ? 'not set' : String.valueOf(machine.InstallDate)));
            lines.add('Installed components: ' + clip(machine.Current_Config__c, 400));
        }

        // 2. Similar resolved cases
        Map<Id, Case> similar = new Map<Id, Case>();
        if (errorCode != null) {
            for (Case x : [
                SELECT Id
                FROM Case
                WHERE IsClosed = true AND Error_Code__c = :errorCode AND Id != :thisCaseId
                LIMIT 100
            ]) {
                similar.put(x.Id, x);
            }
        }
        if (similar.isEmpty() && category != null) {
            if (productId != null) {
                for (Case x : [
                    SELECT Id
                    FROM Case
                    WHERE IsClosed = true AND Issue_Category__c = :category AND Asset.Product2Id = :productId AND Id != :thisCaseId
                    LIMIT 100
                ]) {
                    similar.put(x.Id, x);
                }
            } else {
                for (Case x : [
                    SELECT Id
                    FROM Case
                    WHERE IsClosed = true AND Issue_Category__c = :category AND Id != :thisCaseId
                    LIMIT 100
                ]) {
                    similar.put(x.Id, x);
                }
            }
        }

        // 3. Parts used in those cases (the evidence)
        Map<Id, PartEvidence> evidence = new Map<Id, PartEvidence>();
        if (!similar.isEmpty()) {
            for (Part_Usage_History__c u : [
                SELECT Spare_Part__c, Spare_Part__r.Name, Spare_Part__r.Part_Number__c, Work_Order__r.CaseId
                FROM Part_Usage_History__c
                WHERE Work_Order__r.CaseId IN :similar.keySet() AND Spare_Part__c != null
            ]) {
                PartEvidence found = evidence.get(u.Spare_Part__c);
                if (found == null) {
                    found = new PartEvidence();
                    found.partId = u.Spare_Part__c;
                    found.name = u.Spare_Part__r.Name;
                    found.partNumber = u.Spare_Part__r.Part_Number__c;
                    evidence.put(u.Spare_Part__c, found);
                }
                if (u.Work_Order__r != null && u.Work_Order__r.CaseId != null) {
                    found.caseIds.add(u.Work_Order__r.CaseId);
                }
            }
        }
        List<PartEvidence> ranked = evidence.values();
        ranked.sort();
        List<PartEvidence> shown = new List<PartEvidence>();
        for (PartEvidence candidate : ranked) {
            if (shown.size() < 5) {
                shown.add(candidate);
            }
        }

        // 4. If there is little or no evidence, add compatible catalog parts (not ranked by evidence)
        Boolean addedCatalog = false;
        if (shown.size() < 3 && productId != null) {
            Set<Id> already = new Set<Id>();
            for (PartEvidence candidate : shown) {
                already.add(candidate.partId);
            }
            for (Product_Compatibility__c pc : [
                SELECT Spare_Part__c, Spare_Part__r.Name, Spare_Part__r.Part_Number__c
                FROM Product_Compatibility__c
                WHERE Compatible_Product__c = :productId AND Spare_Part__c != null
                LIMIT 20
            ]) {
                if (!already.contains(pc.Spare_Part__c) && shown.size() < 5) {
                    PartEvidence catalogPart = new PartEvidence();
                    catalogPart.partId = pc.Spare_Part__c;
                    catalogPart.name = pc.Spare_Part__r.Name;
                    catalogPart.partNumber = pc.Spare_Part__r.Part_Number__c;
                    catalogPart.catalogOnly = true;
                    shown.add(catalogPart);
                    already.add(pc.Spare_Part__c);
                    addedCatalog = true;
                }
            }
        }

        lines.add('');
        lines.add('SIMILAR RESOLVED CASES: ' + similar.size() + ' found'
            + ((similar.isEmpty()) ? ', so there is no repair evidence to rank parts.' : '.'));

        if (shown.isEmpty()) {
            lines.add('RECOMMENDED PARTS: none found. No repair evidence and no compatible catalog parts are recorded for this product.');
            return String.join(lines, '\n');
        }

        // 5. Look up compatibility, stock and history for the candidate parts
        List<Id> partIds = new List<Id>();
        for (PartEvidence candidate : shown) {
            partIds.add(candidate.partId);
        }

        Map<Id, String> compatNotes = new Map<Id, String>();
        if (productId != null) {
            for (Product_Compatibility__c pc : [
                SELECT Spare_Part__c, Notes__c
                FROM Product_Compatibility__c
                WHERE Compatible_Product__c = :productId AND Spare_Part__c IN :partIds
            ]) {
                compatNotes.put(pc.Spare_Part__c, pc.Notes__c);
            }
        }

        Map<Id, List<Inventory__c>> stockByPart = new Map<Id, List<Inventory__c>>();
        for (Inventory__c inv : [
            SELECT Product__c, Quantity_On_Hand__c, Reorder_Level__c, Lead_Time_Days__c, Last_Synced__c, Location__r.Name
            FROM Inventory__c
            WHERE Product__c IN :partIds
        ]) {
            if (!stockByPart.containsKey(inv.Product__c)) {
                stockByPart.put(inv.Product__c, new List<Inventory__c>());
            }
            stockByPart.get(inv.Product__c).add(inv);
        }

        Map<Id, String> replacedHere = new Map<Id, String>();
        if (machine != null) {
            for (Part_Usage_History__c prior : [
                SELECT Spare_Part__c, CreatedDate, Work_Order__r.WorkOrderNumber
                FROM Part_Usage_History__c
                WHERE Asset__c = :machine.Id AND Spare_Part__c IN :partIds
                ORDER BY CreatedDate DESC
            ]) {
                if (!replacedHere.containsKey(prior.Spare_Part__c)) {
                    replacedHere.put(prior.Spare_Part__c, prior.CreatedDate.format('yyyy-MM-dd')
                        + ((prior.Work_Order__r == null) ? '' : (' on work order ' + prior.Work_Order__r.WorkOrderNumber)));
                }
            }
        }

        // 6. Build the answer
        lines.add('RECOMMENDED PARTS' + (addedCatalog ? ' (parts marked CATALOG ONLY have no repair evidence and are not ranked)' : ' (most often used in similar fixes first)') + ':');
        Integer total = similar.size();
        Integer position = 0;
        for (PartEvidence candidate : shown) {
            position++;
            String label = candidate.name + ((candidate.partNumber == null) ? '' : (' [' + candidate.partNumber + ']'));
            if (candidate.catalogOnly) {
                lines.add('  ' + position + '. ' + label + ' - CATALOG ONLY: compatible with this model, but no similar resolved case used it.');
            } else {
                Decimal pct = (total == 0) ? 0 : (100.0 * candidate.caseIds.size() / total);
                lines.add('  ' + position + '. ' + label + ' - used in ' + candidate.caseIds.size() + ' of ' + total
                    + ' similar resolved cases (' + pct.setScale(0) + '%)');
            }

            // compatibility
            if (productId == null) {
                lines.add('     Compatibility: machine model unknown, not checked.');
            } else if (compatNotes.containsKey(candidate.partId)) {
                String note = compatNotes.get(candidate.partId);
                lines.add('     Compatibility: compatible with ' + productLabel + ((String.isBlank(note)) ? '' : (' (' + note + ')')) + '.');
            } else {
                lines.add('     Compatibility: NO compatibility record for ' + productLabel + '. Verify the fit before ordering.');
            }

            // stock
            List<Inventory__c> stock = stockByPart.get(candidate.partId);
            if (stock == null || stock.isEmpty()) {
                lines.add('     Stock: no stock record.');
            } else {
                Decimal onHand = 0;
                List<String> places = new List<String>();
                List<String> lowPlaces = new List<String>();
                Decimal leadTime = null;
                Datetime newestSync = null;
                for (Inventory__c inv : stock) {
                    Decimal qty = (inv.Quantity_On_Hand__c == null) ? 0 : inv.Quantity_On_Hand__c;
                    String place = (inv.Location__r == null) ? 'unknown location' : inv.Location__r.Name;
                    onHand += qty;
                    places.add(place + ' ' + qty.setScale(0));
                    if (inv.Reorder_Level__c != null && qty <= inv.Reorder_Level__c) {
                        lowPlaces.add(place);
                    }
                    if (inv.Lead_Time_Days__c != null && (leadTime == null || inv.Lead_Time_Days__c < leadTime)) {
                        leadTime = inv.Lead_Time_Days__c;
                    }
                    if (inv.Last_Synced__c != null && (newestSync == null || inv.Last_Synced__c > newestSync)) {
                        newestSync = inv.Last_Synced__c;
                    }
                }
                String status = (onHand <= 0) ? 'OUT OF STOCK everywhere' : (onHand.setScale(0) + ' in stock');
                lines.add('     Stock: ' + status + ' (' + String.join(places, ', ') + ')'
                    + (lowPlaces.isEmpty() ? '' : ('; at or below reorder level at ' + String.join(lowPlaces, ', ')))
                    + ((leadTime == null) ? '' : ('; restock lead time ' + leadTime.setScale(0) + ' days'))
                    + ((newestSync == null) ? '' : ('; stock last synced ' + newestSync.format('yyyy-MM-dd'))) + '.');
            }

            // installed components and previous replacement on this machine
            if (machine != null) {
                String installedLine = installedMention(machine.Current_Config__c, candidate.partNumber, candidate.name);
                if (installedLine != null) {
                    lines.add('     Installed on this machine: ' + installedLine);
                }
                if (replacedHere.containsKey(candidate.partId)) {
                    lines.add('     Already replaced on this machine: ' + replacedHere.get(candidate.partId)
                        + '. If it was replaced recently, consider another cause.');
                }
            }
        }

        if (machine != null && machine.Warranty_End_Date__c == null) {
            lines.add('');
            lines.add('NOTE: no warranty end date is recorded for this machine, so warranty coverage cannot be confirmed.');
        }
        lines.add('NOTE: this does not confirm warranty coverage of any part. A warranty check does that.');

        return String.join(lines, '\n');
    }

    // ---------- Helpers ----------

    private static Asset loadAsset(Id assetId) {
        return [
            SELECT Id, Name, SerialNumber, Product2Id, Product2.Name, PurchaseDate, InstallDate,
                   Warranty_End_Date__c, Current_Config__c
            FROM Asset
            WHERE Id = :assetId
            LIMIT 1
        ];
    }

    private static Case findCase(String term) {
        Boolean looksLikeId = (term.length() == 15 || term.length() == 18) && term.startsWith('500');
        if (looksLikeId) {
            try {
                Id parsed = Id.valueOf(term);
                List<Case> byId = [
                    SELECT Id, CaseNumber, Error_Code__c, Issue_Category__c, AssetId
                    FROM Case
                    WHERE Id = :parsed
                    LIMIT 1
                ];
                if (!byId.isEmpty()) {
                    return byId[0];
                }
            } catch (Exception e) {
                // not a valid ID, fall through to the case number search
            }
        }
        String digits = term.replaceAll('[^0-9]', '');
        if (String.isNotBlank(digits) && digits.length() <= 15) {
            String pattern = '%' + digits;
            for (Case m : [
                SELECT Id, CaseNumber, Error_Code__c, Issue_Category__c, AssetId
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
        return null;
    }

    private static AssetLookup findAsset(String term) {
        AssetLookup result = new AssetLookup();
        Boolean looksLikeId = (term.length() == 15 || term.length() == 18) && term.startsWith('02i');
        if (looksLikeId) {
            try {
                Id parsed = Id.valueOf(term);
                List<Asset> byId = [SELECT Id FROM Asset WHERE Id = :parsed LIMIT 1];
                if (!byId.isEmpty()) {
                    result.assetId = byId[0].Id;
                    return result;
                }
            } catch (Exception e) {
                // not a valid ID, fall through to the name and serial number search
            }
        }
        List<Asset> matches = [
            SELECT Id, Name, SerialNumber
            FROM Asset
            WHERE Name = :term OR SerialNumber = :term
            LIMIT 5
        ];
        if (matches.isEmpty()) {
            String pattern = '%' + term + '%';
            matches = [
                SELECT Id, Name, SerialNumber
                FROM Asset
                WHERE Name LIKE :pattern OR SerialNumber LIKE :pattern
                ORDER BY Name
                LIMIT 5
            ];
        }
        if (matches.isEmpty()) {
            result.message = 'I could not find a machine matching "' + term + '". Ask the user for the asset name or serial number.';
            return result;
        }
        if (matches.size() == 1) {
            result.assetId = matches[0].Id;
            return result;
        }
        List<String> options = new List<String>();
        for (Asset m : matches) {
            options.add(m.Name + ' (serial ' + ((m.SerialNumber == null) ? 'not set' : m.SerialNumber) + ')');
        }
        result.message = 'Several machines match "' + term + '": ' + String.join(options, '; ') + '. Ask the user which one they mean.';
        return result;
    }

    private static String installedMention(String config, String partNumber, String partName) {
        if (String.isBlank(config)) {
            return null;
        }
        List<String> hits = new List<String>();
        for (String line : config.split('\n')) {
            String lower = line.toLowerCase();
            Boolean byNumber = (partNumber != null && lower.contains(partNumber.toLowerCase()));
            Boolean byName = (partName != null && lower.contains(partName.toLowerCase()));
            if (byNumber || byName) {
                hits.add(line.trim());
            }
        }
        return hits.isEmpty() ? null : String.join(hits, '; ');
    }

    private static String warrantyText(Date warrantyEnd) {
        if (warrantyEnd == null) {
            return 'Warranty: not recorded';
        }
        Integer days = Date.today().daysBetween(warrantyEnd);
        if (days >= 0) {
            return 'Warranty: active until ' + String.valueOf(warrantyEnd) + ' (' + days + ' days left)';
        }
        return 'Warranty: expired on ' + String.valueOf(warrantyEnd) + ' (' + Math.abs(days) + ' days ago)';
    }

    private static String clean(String value) {
        return String.isBlank(value) ? null : value.trim();
    }

    private static String clip(String value, Integer maxLength) {
        if (String.isBlank(value)) {
            return 'none recorded';
        }
        return value.replace('\n', '; ').replace('\r', ' ').abbreviate(maxLength);
    }

    public class AssetLookup {
        public Id assetId;
        public String message;
    }

    public class PartEvidence implements Comparable {
        public Id partId;
        public String name;
        public String partNumber;
        public Boolean catalogOnly = false;
        public Set<Id> caseIds = new Set<Id>();

        // Parts used in the most similar cases come first
        public Integer compareTo(Object other) {
            PartEvidence o = (PartEvidence) other;
            if (caseIds.size() > o.caseIds.size()) {
                return -1;
            }
            if (caseIds.size() < o.caseIds.size()) {
                return 1;
            }
            return 0;
        }
    }

    public class ActionRequest {
        @InvocableVariable(label='Case Number or ID' required=false description='Optional. The case number or Salesforce ID. When given, the machine, error code and issue category are taken from the case.')
        public String caseNumberOrId;

        @InvocableVariable(label='Asset Name, Serial Number or ID' required=false description='Optional. The machine (asset) the part is for, when no case is involved.')
        public String assetNameOrSerial;

        @InvocableVariable(label='Product Name' required=false description='Optional. The machine product or model, when neither a case nor an asset is known.')
        public String productName;

        @InvocableVariable(label='Error Code' required=false description='Optional. The error code shown by the machine, for example E-204.')
        public String errorCode;

        @InvocableVariable(label='Issue Category' required=false description='Optional. One of Hydraulic, Electrical, Mechanical, Software, Calibration or Other.')
        public String issueCategory;
    }
}

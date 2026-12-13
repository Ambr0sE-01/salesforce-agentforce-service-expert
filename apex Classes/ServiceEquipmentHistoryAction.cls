public with sharing class ServiceEquipmentHistoryAction {

    // Used by the Equipment & Product subagent in Service Expert.
    // Read-only. Gathers the full history of one asset (machine): installation and warranty details,
    // service cases, work orders and repairs, parts replaced, maintenance activity and recurring failures,
    // so the agent can summarize it.

    @InvocableMethod(
        label='Get Equipment History'
        description='Returns the full history of a machine (asset): installation and warranty details, service cases, work orders and repairs, parts replaced, maintenance activity, and recurring failures. Use it to summarize equipment history.'
    )
    public static List<String> getHistory(List<ActionRequest> requests) {
        List<String> results = new List<String>();
        for (ActionRequest req : requests) {
            try {
                results.add(handle(req));
            } catch (Exception e) {
                results.add('Error reading the equipment history: ' + e.getMessage());
            }
        }
        return results;
    }

    private static String handle(ActionRequest req) {
        String term = (req.assetNameOrSerial == null) ? '' : req.assetNameOrSerial.trim();
        if (String.isBlank(term)) {
            return 'Please tell me which machine to look at (asset name, serial number or ID).';
        }
        AssetLookup lookup = findAsset(term);
        if (lookup.message != null) {
            return lookup.message;
        }
        Id assetId = lookup.assetId;

        Asset a = [
            SELECT Id, Name, SerialNumber, InstallDate, PurchaseDate, UsageEndDate, Status,
                   Account.Name, Product2.Name, Product2.Model_Number__c,
                   Warranty_End_Date__c, Current_Config__c
            FROM Asset
            WHERE Id = :assetId
            LIMIT 1
        ];

        List<String> lines = new List<String>();

        // 1. Installation and warranty
        lines.add('EQUIPMENT: ' + a.Name);
        lines.add('Product: ' + ((a.Product2 == null) ? 'not set' : a.Product2.Name)
            + ' | Model: ' + ((a.Product2 == null) ? 'not set' : nz(a.Product2.Model_Number__c))
            + ' | Serial: ' + nz(a.SerialNumber)
            + ' | Status: ' + nz(a.Status));
        lines.add('Customer: ' + ((a.Account == null) ? 'not set' : a.Account.Name)
            + ' | Purchased: ' + dateText(a.PurchaseDate)
            + ' | Installed: ' + dateText(a.InstallDate));
        lines.add(warrantyText(a.Warranty_End_Date__c));
        lines.add('Current configuration: ' + clip(a.Current_Config__c, 500));

        // 2. Service cases
        List<Case> cases = [
            SELECT CaseNumber, Subject, Status, Priority, IsEscalated, IsClosed, CreatedDate, ClosedDate,
                   Error_Code__c, Issue_Category__c, Resolution_Type__c, Resolution_Summary__c
            FROM Case
            WHERE AssetId = :a.Id
            ORDER BY CreatedDate DESC
            LIMIT 25
        ];
        Integer openCases = 0;
        Integer escalated = 0;
        for (Case c : cases) {
            if (!c.IsClosed) {
                openCases++;
            }
            if (c.IsEscalated) {
                escalated++;
            }
        }
        lines.add('');
        lines.add('SERVICE CASES (' + cases.size() + ' total, ' + openCases + ' open, ' + escalated + ' escalated), newest first:');
        if (cases.isEmpty()) {
            lines.add('  none');
        }
        for (Case c : cases) {
            lines.add('  ' + c.CaseNumber + ' (' + c.CreatedDate.format('yyyy-MM-dd') + '): ' + nz(c.Subject)
                + ' | Status: ' + nz(c.Status)
                + ' | Error code: ' + nz(c.Error_Code__c)
                + ' | Category: ' + nz(c.Issue_Category__c)
                + ' | Resolution: ' + nz(c.Resolution_Type__c));
            if (String.isNotBlank(c.Resolution_Summary__c)) {
                lines.add('    Fix: ' + clip(c.Resolution_Summary__c, 250));
            }
        }

        // 3. Work orders, repairs and maintenance
        List<WorkOrder> orders = [
            SELECT Id, WorkOrderNumber, Subject, Status, CreatedDate, Repair_Type__c, Resolution_Summary__c,
                   Hours_Spent__c, First_Time_Fix__c, Technician_Outcome__c, Issue_Category__c, Resolution_Type__c
            FROM WorkOrder
            WHERE AssetId = :a.Id
            ORDER BY CreatedDate DESC
            LIMIT 25
        ];
        Integer firstFix = 0;
        Integer corrective = 0;
        Integer maintenance = 0;
        Decimal totalHours = 0;
        String lastMaintenance = null;
        for (WorkOrder wo : orders) {
            if (wo.First_Time_Fix__c) {
                firstFix++;
            }
            if (wo.Hours_Spent__c != null) {
                totalHours += wo.Hours_Spent__c;
            }
            if (wo.Repair_Type__c == 'Corrective') {
                corrective++;
            }
            if (wo.Repair_Type__c == 'Preventive' || wo.Repair_Type__c == 'Inspection') {
                maintenance++;
                if (lastMaintenance == null) {
                    lastMaintenance = wo.CreatedDate.format('yyyy-MM-dd');
                }
            }
        }
        lines.add('');
        lines.add('WORK ORDERS (' + orders.size() + ' total: ' + corrective + ' corrective repairs, ' + maintenance
            + ' maintenance or inspection visits; ' + totalHours.setScale(1) + ' technician hours'
            + (orders.isEmpty() ? '' : ('; first-time fix on ' + firstFix + ' of ' + orders.size())) + '), newest first:');
        if (orders.isEmpty()) {
            lines.add('  none');
        }
        for (WorkOrder wo : orders) {
            lines.add('  ' + wo.WorkOrderNumber + ' (' + wo.CreatedDate.format('yyyy-MM-dd') + '): ' + nz(wo.Subject)
                + ' | Status: ' + nz(wo.Status)
                + ' | Type: ' + nz(wo.Repair_Type__c)
                + ' | Outcome: ' + nz(wo.Technician_Outcome__c)
                + ' | Hours: ' + ((wo.Hours_Spent__c == null) ? 'not set' : String.valueOf(wo.Hours_Spent__c)));
            if (String.isNotBlank(wo.Resolution_Summary__c)) {
                lines.add('    Work done: ' + clip(wo.Resolution_Summary__c, 250));
            }
        }
        lines.add('Last maintenance or inspection visit: ' + ((lastMaintenance == null) ? 'none recorded' : lastMaintenance));

        // 4. Parts replaced
        List<Part_Usage_History__c> parts = [
            SELECT Quantity__c, CreatedDate, Spare_Part__r.Name, Spare_Part__r.Part_Number__c, Work_Order__r.WorkOrderNumber
            FROM Part_Usage_History__c
            WHERE Asset__c = :a.Id
            ORDER BY CreatedDate DESC
            LIMIT 25
        ];
        lines.add('');
        lines.add('PARTS REPLACED (' + parts.size() + '):');
        if (parts.isEmpty()) {
            lines.add('  none recorded');
        }
        for (Part_Usage_History__c p : parts) {
            String partName = (p.Spare_Part__r == null) ? 'unknown part' : p.Spare_Part__r.Name;
            String partNo = (p.Spare_Part__r == null || p.Spare_Part__r.Part_Number__c == null) ? '' : (' [' + p.Spare_Part__r.Part_Number__c + ']');
            lines.add('  ' + p.CreatedDate.format('yyyy-MM-dd') + ': ' + partName + partNo
                + ((p.Quantity__c == null) ? '' : (' x' + p.Quantity__c.setScale(0)))
                + ((p.Work_Order__r == null) ? '' : (' on ' + p.Work_Order__r.WorkOrderNumber)));
        }

        // 5. Recurring failures (the same error code or issue category more than once)
        Map<String, Integer> failureCounts = new Map<String, Integer>();
        for (Case c : cases) {
            String key = failureKey(c.Issue_Category__c, c.Error_Code__c);
            if (key != null) {
                failureCounts.put(key, (failureCounts.containsKey(key) ? failureCounts.get(key) : 0) + 1);
            }
        }
        List<String> recurring = new List<String>();
        for (String key : failureCounts.keySet()) {
            if (failureCounts.get(key) >= 2) {
                recurring.add(key + ': ' + failureCounts.get(key) + ' cases');
            }
        }
        lines.add('');
        lines.add('RECURRING FAILURES (same issue reported more than once):');
        if (recurring.isEmpty()) {
            lines.add('  none detected');
        } else {
            for (String r : recurring) {
                lines.add('  ' + r);
            }
        }

        return String.join(lines, '\n');
    }

    // ---------- Helpers ----------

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

        List<Asset> exact = [
            SELECT Id, Name, SerialNumber
            FROM Asset
            WHERE Name = :term OR SerialNumber = :term
            LIMIT 5
        ];
        if (exact.size() == 1) {
            result.assetId = exact[0].Id;
            return result;
        }
        List<Asset> matches = exact;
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
            options.add(m.Name + ' (serial ' + nz(m.SerialNumber) + ')');
        }
        result.message = 'Several machines match "' + term + '": ' + String.join(options, '; ') + '. Ask the user which one they mean.';
        return result;
    }

    private static String failureKey(String category, String errorCode) {
        if (String.isBlank(category) && String.isBlank(errorCode)) {
            return null;
        }
        return nz(category) + ' / error code ' + nz(errorCode);
    }

    private static String dateText(Date value) {
        return (value == null) ? 'not set' : String.valueOf(value);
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

    private static String nz(String value) {
        return String.isBlank(value) ? 'not set' : value;
    }

    private static String clip(String value, Integer maxLength) {
        if (String.isBlank(value)) {
            return 'none';
        }
        return value.replace('\n', ' ').replace('\r', ' ').abbreviate(maxLength);
    }

    public class AssetLookup {
        public Id assetId;
        public String message;
    }

    public class ActionRequest {
        @InvocableVariable(label='Asset Name, Serial Number or ID' required=true description='The name, serial number or Salesforce ID of the machine (asset) whose history to summarize')
        public String assetNameOrSerial;
    }
}

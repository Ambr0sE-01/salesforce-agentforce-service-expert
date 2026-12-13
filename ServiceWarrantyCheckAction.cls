public with sharing class ServiceWarrantyCheckAction {

    // Used by the Warranty subagent in Service Expert.
    // Read-only. Evaluates whether a repair on a machine is likely covered by warranty, using:
    //   - product registration details (purchase and install dates),
    //   - the machine's warranty records (dates, coverage type, covered components, terms, status),
    //   - the service history (cases, repairs, preventive maintenance),
    //   - installed components,
    //   - prior warranty claims, including rejected ones for the same error code.
    // It returns the facts and a rule-based assessment with the reasons. The assessment is guidance only;
    // a person confirms the final decision.
    //
    // Assessment levels, worst wins:
    //   NOT ELIGIBLE > NEEDS REVIEW > PARTLY ELIGIBLE > LIKELY ELIGIBLE

    @InvocableMethod(
        label='Check Warranty'
        description='Checks whether a repair on a machine is likely covered by warranty. Looks at registration dates, the warranty records and covered components, service history, installed components and prior warranty claims, and returns the facts plus a rule-based assessment with reasons. Provide a case number or a machine, and optionally the component in question.'
    )
    public static List<String> check(List<ActionRequest> requests) {
        List<String> results = new List<String>();
        for (ActionRequest req : requests) {
            try {
                results.add(handle(req));
            } catch (Exception e) {
                results.add('Error checking the warranty: ' + e.getMessage());
            }
        }
        return results;
    }

    private static String handle(ActionRequest req) {
        // 1. Find the case and/or the machine
        Case c = null;
        Asset a = null;
        String caseTerm = clean(req.caseNumberOrId);
        if (caseTerm != null) {
            c = findCase(caseTerm);
            if (c == null) {
                return 'I could not find a case matching "' + caseTerm + '". Ask the user to check the case number.';
            }
            if (c.AssetId != null) {
                a = loadAsset(c.AssetId);
            }
        }
        String assetTerm = clean(req.assetNameOrSerial);
        if (a == null && assetTerm != null) {
            AssetLookup lookup = findAsset(assetTerm);
            if (lookup.message != null) {
                return lookup.message;
            }
            a = loadAsset(lookup.assetId);
        }
        if (a == null) {
            return 'I need a machine to check. Ask the user for a case number that has a machine linked, or the machine name or serial number.';
        }

        String errorCode = clean(req.errorCode);
        if (errorCode == null && c != null) {
            errorCode = clean(c.Error_Code__c);
        }
        String component = clean(req.componentName);
        String workType = (clean(req.workType) == null) ? 'parts and labor' : clean(req.workType).toLowerCase();

        // The date to judge the warranty on: when the case was opened, otherwise today
        Date evalDate = (c == null) ? Date.today() : c.CreatedDate.date();
        Integer level = 0;
        List<String> reasons = new List<String>();

        // 2. Warranty records
        List<Warranty__c> warranties = [
            SELECT Name, Start_Date__c, End_Date__c, Coverage_Type__c, Covered_Components__c, Terms__c, Status__c
            FROM Warranty__c
            WHERE Asset__c = :a.Id
            ORDER BY Start_Date__c DESC
        ];
        Warranty__c applicable = null;
        Warranty__c lastExpired = null;
        Boolean voided = false;
        for (Warranty__c w : warranties) {
            if (w.Status__c == 'Voided') {
                voided = true;
                continue;
            }
            Boolean started = (w.Start_Date__c == null || w.Start_Date__c <= evalDate);
            Boolean notEnded = (w.End_Date__c == null || w.End_Date__c >= evalDate);
            if (started && notEnded) {
                if (applicable == null) {
                    applicable = w;
                }
            } else if (w.End_Date__c != null && w.End_Date__c < evalDate && lastExpired == null) {
                lastExpired = w;
            }
        }

        List<String> lines = new List<String>();
        lines.add('MACHINE: ' + a.Name + ' | Product: ' + ((a.Product2 == null) ? 'not set' : a.Product2.Name)
            + ' | Serial: ' + nz(a.SerialNumber));
        lines.add('REGISTRATION: Purchased ' + dateText(a.PurchaseDate) + ' | Installed ' + dateText(a.InstallDate)
            + ' | Asset status: ' + nz(a.Status));
        lines.add('Judged on: ' + String.valueOf(evalDate) + ((c == null) ? ' (today)' : (' (the date case ' + c.CaseNumber + ' was opened)'))
            + ((component == null) ? '' : (' | Component in question: ' + component))
            + ' | Work type: ' + workType);
        lines.add('Installed components: ' + clip(a.Current_Config__c, 400));

        lines.add('');
        lines.add('WARRANTY RECORDS (' + warranties.size() + '):');
        if (warranties.isEmpty()) {
            lines.add('  none recorded. Asset warranty end date: ' + dateText(a.Warranty_End_Date__c));
        }
        for (Warranty__c w : warranties) {
            lines.add('  ' + w.Name + ' | ' + dateText(w.Start_Date__c) + ' to ' + dateText(w.End_Date__c)
                + ' | Coverage: ' + nz(w.Coverage_Type__c) + ' | Status: ' + nz(w.Status__c));
            lines.add('    Covered components: ' + clip(w.Covered_Components__c, 250));
            lines.add('    Terms: ' + clip(w.Terms__c, 350));
        }

        // 3. Is the machine in warranty on that date?
        if (warranties.isEmpty()) {
            if (a.Warranty_End_Date__c == null) {
                level = Math.max(level, 2);
                reasons.add('No warranty record and no warranty end date are recorded for this machine.');
            } else if (a.Warranty_End_Date__c < evalDate) {
                level = Math.max(level, 3);
                reasons.add('The warranty end date on the asset (' + String.valueOf(a.Warranty_End_Date__c) + ') is before ' + String.valueOf(evalDate) + '. No warranty terms are recorded.');
            } else {
                level = Math.max(level, 2);
                reasons.add('The asset shows a warranty until ' + String.valueOf(a.Warranty_End_Date__c) + ', but no warranty terms are recorded, so coverage cannot be confirmed.');
            }
        } else if (voided && applicable == null) {
            level = Math.max(level, 3);
            reasons.add('A warranty record for this machine is marked Voided.');
        } else if (applicable == null) {
            level = Math.max(level, 3);
            if (lastExpired != null) {
                Integer daysAgo = lastExpired.End_Date__c.daysBetween(evalDate);
                reasons.add('The warranty ended on ' + String.valueOf(lastExpired.End_Date__c) + ', ' + daysAgo + ' days before ' + String.valueOf(evalDate) + '.');
            } else {
                reasons.add('No warranty record covers ' + String.valueOf(evalDate) + '.');
            }
        } else {
            Integer daysLeft = evalDate.daysBetween(applicable.End_Date__c == null ? evalDate : applicable.End_Date__c);
            reasons.add('The machine is within warranty on ' + String.valueOf(evalDate) + ' (' + applicable.Name + ', ' + nz(applicable.Coverage_Type__c)
                + ', ends ' + dateText(applicable.End_Date__c) + ((applicable.End_Date__c == null) ? '' : (', ' + daysLeft + ' days after that date')) + ').');

            // 4. Coverage type against the kind of work
            String type = (applicable.Coverage_Type__c == null) ? '' : applicable.Coverage_Type__c;
            Boolean needsLabor = workType.contains('labor');
            Boolean needsParts = workType.contains('part');
            if (type == 'Parts Only' && needsLabor) {
                level = Math.max(level, 1);
                reasons.add('Coverage is Parts Only, so labor is not covered.');
            } else if (type == 'Labor Only' && needsParts) {
                level = Math.max(level, 1);
                reasons.add('Coverage is Labor Only, so parts are not covered.');
            }

            // 5. Is the component covered?
            if (component != null) {
                ComponentCheck cc = checkComponent(component, applicable.Covered_Components__c);
                level = Math.max(level, cc.level);
                reasons.add(cc.text);
            }

            // 6. Maintenance condition in the terms
            String terms = (applicable.Terms__c == null) ? '' : applicable.Terms__c.toLowerCase();
            Integer maintenanceVisits = 0;
            for (WorkOrder wo : [
                SELECT Repair_Type__c
                FROM WorkOrder
                WHERE AssetId = :a.Id AND (Repair_Type__c = 'Preventive' OR Repair_Type__c = 'Inspection')
                LIMIT 50
            ]) {
                maintenanceVisits++;
            }
            if (terms.contains('maintenance') && maintenanceVisits == 0) {
                level = Math.max(level, 2);
                reasons.add('The terms mention scheduled maintenance, but no preventive or inspection visit is recorded for this machine.');
            }
        }

        // 7. Prior claims
        List<Warranty_Claim__c> claims = [
            SELECT Claim_Date__c, Status__c, Claim_Amount__c, Decision_Reason__c, Case__r.CaseNumber, Case__r.Error_Code__c
            FROM Warranty_Claim__c
            WHERE Asset__c = :a.Id
            ORDER BY Claim_Date__c DESC
            LIMIT 10
        ];
        lines.add('');
        lines.add('PRIOR WARRANTY CLAIMS (' + claims.size() + '):');
        if (claims.isEmpty()) {
            lines.add('  none');
        }
        for (Warranty_Claim__c cl : claims) {
            lines.add('  ' + dateText(cl.Claim_Date__c) + ' | ' + nz(cl.Status__c)
                + ' | ' + ((cl.Claim_Amount__c == null) ? 'amount not set' : ('$' + cl.Claim_Amount__c.setScale(2)))
                + ' | Case: ' + ((cl.Case__r == null) ? 'none' : cl.Case__r.CaseNumber)
                + ' | Error code: ' + ((cl.Case__r == null) ? 'none' : nz(cl.Case__r.Error_Code__c)));
            lines.add('    Reason: ' + clip(cl.Decision_Reason__c, 250));
            Boolean sameCode = (errorCode != null && cl.Case__r != null && cl.Case__r.Error_Code__c == errorCode);
            if (sameCode && cl.Status__c == 'Rejected' && (c == null || cl.Case__r.CaseNumber != c.CaseNumber)) {
                level = Math.max(level, 2);
                reasons.add('A claim for the same error code (' + errorCode + ') on this machine was Rejected on ' + dateText(cl.Claim_Date__c) + ': ' + clip(cl.Decision_Reason__c, 200));
            } else if (sameCode && (c == null || cl.Case__r.CaseNumber != c.CaseNumber)) {
                reasons.add('An earlier claim for the same error code (' + errorCode + ') was ' + nz(cl.Status__c) + ' on ' + dateText(cl.Claim_Date__c) + '. This is a repeat failure.');
            }
        }

        // 8. Service history
        Integer caseCount = [SELECT COUNT() FROM Case WHERE AssetId = :a.Id];
        List<WorkOrder> orders = [
            SELECT Repair_Type__c, CreatedDate
            FROM WorkOrder
            WHERE AssetId = :a.Id
            ORDER BY CreatedDate DESC
            LIMIT 50
        ];
        Integer corrective = 0;
        Integer maintenance = 0;
        for (WorkOrder wo : orders) {
            if (wo.Repair_Type__c == 'Corrective') {
                corrective++;
            }
            if (wo.Repair_Type__c == 'Preventive' || wo.Repair_Type__c == 'Inspection') {
                maintenance++;
            }
        }
        lines.add('');
        lines.add('SERVICE HISTORY: ' + caseCount + ' cases, ' + corrective + ' corrective repairs, ' + maintenance + ' preventive or inspection visits.');

        // 9. Assessment
        String[] labels = new String[]{ 'LIKELY ELIGIBLE', 'PARTLY ELIGIBLE', 'NEEDS REVIEW', 'NOT ELIGIBLE' };
        lines.add('');
        lines.add('ASSESSMENT (guidance only, a person confirms the final decision): ' + labels[level]);
        lines.add('Reasons:');
        for (String r : reasons) {
            lines.add('  - ' + r);
        }

        return String.join(lines, '\n');
    }

    // ---------- Component check ----------

    private static ComponentCheck checkComponent(String component, String coveredText) {
        ComponentCheck result = new ComponentCheck();
        String lowerComponent = component.toLowerCase();
        String covered = (coveredText == null) ? '' : coveredText.toLowerCase();

        if (String.isBlank(covered)) {
            result.level = 2;
            result.text = 'No covered components are listed, so coverage of "' + component + '" cannot be confirmed.';
            return result;
        }

        List<String> consumableWords = new List<String>{ 'filter', 'coolant', 'belt', 'oil', 'fuse', 'lubricant', 'grease' };
        // Words that show the item is a real part, not a consumable (for example a coolant pump seal)
        List<String> partHints = new List<String>{ 'pump', 'seal', 'sensor', 'regulator', 'module', 'injector', 'valve', 'controller', 'motor', 'bearing' };
        Boolean isConsumable = false;
        for (String word : consumableWords) {
            if (lowerComponent.contains(word)) {
                isConsumable = true;
            }
        }
        for (String partWord : partHints) {
            if (lowerComponent.contains(partWord)) {
                isConsumable = false;
            }
        }
        if (isConsumable && covered.contains('consumable')) {
            result.level = 3;
            result.text = '"' + component + '" looks like a consumable, and the warranty excludes consumables (' + coveredText + ').';
            return result;
        }
        if (covered.contains('all components')) {
            result.level = 0;
            result.text = 'The warranty covers all components except the listed exclusions, and "' + component + '" is not excluded (' + coveredText + ').';
            return result;
        }
        Boolean listed = covered.contains(lowerComponent);
        if (!listed) {
            for (String word : lowerComponent.split(' ')) {
                if (word.length() >= 4 && covered.contains(word)) {
                    listed = true;
                }
            }
        }
        if (listed) {
            result.level = 0;
            result.text = '"' + component + '" appears in the covered components (' + coveredText + ').';
        } else {
            result.level = 2;
            result.text = '"' + component + '" is NOT listed in the covered components (' + coveredText + ').';
        }
        return result;
    }

    // ---------- Helpers ----------

    private static Asset loadAsset(Id assetId) {
        return [
            SELECT Id, Name, SerialNumber, Status, PurchaseDate, InstallDate, Product2.Name,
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
                List<Case> byId = [SELECT Id, CaseNumber, CreatedDate, Error_Code__c, AssetId FROM Case WHERE Id = :parsed LIMIT 1];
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
                SELECT Id, CaseNumber, CreatedDate, Error_Code__c, AssetId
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
            options.add(m.Name + ' (serial ' + nz(m.SerialNumber) + ')');
        }
        result.message = 'Several machines match "' + term + '": ' + String.join(options, '; ') + '. Ask the user which one they mean.';
        return result;
    }

    private static String dateText(Date value) {
        return (value == null) ? 'not set' : String.valueOf(value);
    }

    private static String clean(String value) {
        return String.isBlank(value) ? null : value.trim();
    }

    private static String nz(String value) {
        return String.isBlank(value) ? 'not set' : value;
    }

    private static String clip(String value, Integer maxLength) {
        if (String.isBlank(value)) {
            return 'none recorded';
        }
        return value.replace('\n', '; ').replace('\r', ' ').abbreviate(maxLength);
    }

    public class ComponentCheck {
        public Integer level = 0;
        public String text;
    }

    public class AssetLookup {
        public Id assetId;
        public String message;
    }

    public class ActionRequest {
        @InvocableVariable(label='Case Number or ID' required=false description='Optional. The case number or Salesforce ID. The warranty is judged on the date the case was opened, and the machine and error code are taken from the case.')
        public String caseNumberOrId;

        @InvocableVariable(label='Asset Name, Serial Number or ID' required=false description='Optional. The machine to check, when no case is involved.')
        public String assetNameOrSerial;

        @InvocableVariable(label='Component' required=false description='Optional. The part or component the question is about, for example coolant pump seal or fuel filter.')
        public String componentName;

        @InvocableVariable(label='Work Type' required=false description='Optional. What the repair needs: parts, labor, or parts and labor. Defaults to parts and labor.')
        public String workType;

        @InvocableVariable(label='Error Code' required=false description='Optional. The error code, used to find earlier claims for the same failure. Taken from the case when not given.')
        public String errorCode;
    }
}

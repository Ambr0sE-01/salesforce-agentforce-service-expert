public with sharing class ServiceCaseContextAction {

    // Used by the Case Support subagent in Service Expert.
    // Read-only. Gathers everything recorded about one service case so the agent can summarize it:
    // case details, technician notes (case comments), customer communications (emails),
    // status/owner/escalation history, related work orders with resolutions and parts used,
    // the equipment (asset) and any linked known product issue.

    @InvocableMethod(
        label='Get Case Context'
        description='Returns everything recorded about a service case: details, technician notes, customer emails, status and escalation history, related work orders with resolutions and parts used, the equipment, and any linked known product issue. Use it to summarize a case.'
    )
    public static List<String> getContext(List<ActionRequest> requests) {
        List<String> results = new List<String>();
        for (ActionRequest req : requests) {
            try {
                results.add(handle(req));
            } catch (Exception e) {
                results.add('Error reading the case: ' + e.getMessage());
            }
        }
        return results;
    }

    private static String handle(ActionRequest req) {
        String term = (req.caseNumberOrId == null) ? '' : req.caseNumberOrId.trim();
        if (String.isBlank(term)) {
            return 'Please tell me which case to look at (case number or ID).';
        }
        CaseLookup lookup = findCase(term);
        if (lookup.message != null) {
            return lookup.message;
        }
        Id caseId = lookup.caseId;

        Case c = [
            SELECT Id, CaseNumber, Subject, Description, Status, Priority, Origin, Type, IsEscalated, IsClosed,
                   CreatedDate, ClosedDate, Account.Name, Contact.Name,
                   AssetId, Asset.Name, Asset.SerialNumber, Asset.InstallDate, Asset.Warranty_End_Date__c,
                   Asset.Product2.Name, Asset.Product2.Model_Number__c,
                   Error_Code__c, Issue_Category__c, Resolution_Type__c, Resolution_Summary__c,
                   Product_Issue__c, Product_Issue__r.Name, Product_Issue__r.Severity__c, Product_Issue__r.Status__c,
                   Product_Issue__r.Root_Cause__c, Product_Issue__r.Recommended_Action__c
            FROM Case
            WHERE Id = :caseId
            LIMIT 1
        ];

        List<String> lines = new List<String>();

        // 1. Case details
        lines.add('CASE ' + c.CaseNumber + ': ' + nz(c.Subject));
        lines.add('Status: ' + nz(c.Status) + ' | Priority: ' + nz(c.Priority) + ' | Origin: ' + nz(c.Origin)
            + ' | Escalated: ' + (c.IsEscalated ? 'yes' : 'no'));
        lines.add('Opened: ' + c.CreatedDate.format('yyyy-MM-dd')
            + ((c.ClosedDate == null) ? ' | Still open' : (' | Closed: ' + c.ClosedDate.format('yyyy-MM-dd'))));
        lines.add('Customer: ' + ((c.Account == null) ? 'not set' : c.Account.Name)
            + ' | Contact: ' + ((c.Contact == null) ? 'not set' : c.Contact.Name));
        lines.add('Error code: ' + nz(c.Error_Code__c) + ' | Issue category: ' + nz(c.Issue_Category__c));
        lines.add('Problem description: ' + clip(c.Description, 1200));
        if (c.IsClosed || c.Resolution_Type__c != null || c.Resolution_Summary__c != null) {
            lines.add('Resolution type: ' + nz(c.Resolution_Type__c) + ' | Resolution summary: ' + clip(c.Resolution_Summary__c, 600));
        }

        // 2. Equipment
        if (c.AssetId != null) {
            lines.add('');
            lines.add('EQUIPMENT: ' + c.Asset.Name
                + ' | Product: ' + ((c.Asset.Product2 == null) ? 'not set' : c.Asset.Product2.Name)
                + ' | Model: ' + ((c.Asset.Product2 == null) ? 'not set' : nz(c.Asset.Product2.Model_Number__c))
                + ' | Serial: ' + nz(c.Asset.SerialNumber)
                + ' | Installed: ' + ((c.Asset.InstallDate == null) ? 'not set' : String.valueOf(c.Asset.InstallDate))
                + ' | ' + warrantyText(c.Asset.Warranty_End_Date__c));
        } else {
            lines.add('');
            lines.add('EQUIPMENT: no asset is linked to this case.');
        }

        // 3. Known product issue
        if (c.Product_Issue__c != null) {
            lines.add('');
            lines.add('LINKED KNOWN ISSUE: ' + c.Product_Issue__r.Name
                + ' | Severity: ' + nz(c.Product_Issue__r.Severity__c)
                + ' | Status: ' + nz(c.Product_Issue__r.Status__c));
            lines.add('  Root cause: ' + clip(c.Product_Issue__r.Root_Cause__c, 400));
            lines.add('  Recommended action: ' + clip(c.Product_Issue__r.Recommended_Action__c, 400));
        }

        // 4. Technician notes
        List<CaseComment> comments = [
            SELECT CommentBody, CreatedDate, CreatedBy.Name, IsPublished
            FROM CaseComment
            WHERE ParentId = :c.Id
            ORDER BY CreatedDate ASC
            LIMIT 15
        ];
        lines.add('');
        lines.add('TECHNICIAN AND AGENT NOTES (' + comments.size() + '):');
        if (comments.isEmpty()) {
            lines.add('  none recorded');
        }
        for (CaseComment cc : comments) {
            lines.add('  ' + cc.CreatedDate.format('yyyy-MM-dd') + ' ' + cc.CreatedBy.Name
                + (cc.IsPublished ? ' (visible to customer)' : '') + ': ' + clip(cc.CommentBody, 400));
        }

        // 5. Customer communications
        List<EmailMessage> emails = [
            SELECT Subject, TextBody, Incoming, MessageDate, FromAddress
            FROM EmailMessage
            WHERE ParentId = :c.Id
            ORDER BY MessageDate ASC
            LIMIT 8
        ];
        lines.add('');
        lines.add('CUSTOMER COMMUNICATIONS (' + emails.size() + ' emails):');
        if (emails.isEmpty()) {
            lines.add('  none recorded');
        }
        for (EmailMessage em : emails) {
            lines.add('  ' + ((em.MessageDate == null) ? '' : em.MessageDate.format('yyyy-MM-dd') + ' ')
                + (em.Incoming ? 'FROM customer' : 'TO customer') + ' - ' + nz(em.Subject) + ': ' + clip(em.TextBody, 400));
        }

        // 6. Status, owner and escalation history
        List<CaseHistory> history = [
            SELECT Field, OldValue, NewValue, CreatedDate
            FROM CaseHistory
            WHERE CaseId = :c.Id
            ORDER BY CreatedDate ASC
            LIMIT 30
        ];
        List<String> historyLines = new List<String>();
        for (CaseHistory h : history) {
            if (h.Field == 'created') {
                continue;
            }
            if (h.NewValue == null && h.OldValue == null) {
                continue;
            }
            String oldText = (h.OldValue == null) ? '(empty)' : String.valueOf(h.OldValue);
            String newText = (h.NewValue == null) ? '(empty)' : String.valueOf(h.NewValue);
            historyLines.add('  ' + h.CreatedDate.format('yyyy-MM-dd') + ' ' + h.Field + ': '
                + clip(oldText, 60) + ' -> ' + clip(newText, 60));
        }
        lines.add('');
        lines.add('STATUS AND ESCALATION HISTORY (' + historyLines.size() + ' changes):');
        if (historyLines.isEmpty()) {
            lines.add('  none recorded');
        } else {
            lines.addAll(historyLines);
        }

        // 7. Related work orders and the parts used
        List<WorkOrder> orders = [
            SELECT Id, WorkOrderNumber, Subject, Status, CreatedDate, Repair_Type__c, Resolution_Summary__c,
                   Hours_Spent__c, First_Time_Fix__c, Technician_Outcome__c
            FROM WorkOrder
            WHERE CaseId = :c.Id
            ORDER BY CreatedDate ASC
            LIMIT 10
        ];
        Map<Id, List<String>> partsByOrder = new Map<Id, List<String>>();
        if (!orders.isEmpty()) {
            Map<Id, WorkOrder> orderMap = new Map<Id, WorkOrder>(orders);
            for (Part_Usage_History__c p : [
                SELECT Work_Order__c, Quantity__c, Spare_Part__r.Name, Spare_Part__r.Part_Number__c
                FROM Part_Usage_History__c
                WHERE Work_Order__c IN :orderMap.keySet()
            ]) {
                if (!partsByOrder.containsKey(p.Work_Order__c)) {
                    partsByOrder.put(p.Work_Order__c, new List<String>());
                }
                String partName = (p.Spare_Part__r == null) ? 'unknown part' : p.Spare_Part__r.Name;
                String partNo = (p.Spare_Part__r == null || p.Spare_Part__r.Part_Number__c == null) ? '' : (' [' + p.Spare_Part__r.Part_Number__c + ']');
                String qty = (p.Quantity__c == null) ? '' : (' x' + p.Quantity__c.setScale(0));
                partsByOrder.get(p.Work_Order__c).add(partName + partNo + qty);
            }
        }
        lines.add('');
        lines.add('RELATED WORK ORDERS (' + orders.size() + '):');
        if (orders.isEmpty()) {
            lines.add('  none');
        }
        for (WorkOrder wo : orders) {
            lines.add('  ' + wo.WorkOrderNumber + ' (' + wo.CreatedDate.format('yyyy-MM-dd') + '): ' + nz(wo.Subject)
                + ' | Status: ' + nz(wo.Status)
                + ' | Repair type: ' + nz(wo.Repair_Type__c)
                + ' | Outcome: ' + nz(wo.Technician_Outcome__c)
                + ' | First-time fix: ' + (wo.First_Time_Fix__c ? 'yes' : 'no')
                + ' | Hours: ' + ((wo.Hours_Spent__c == null) ? 'not set' : String.valueOf(wo.Hours_Spent__c)));
            lines.add('    Resolution: ' + clip(wo.Resolution_Summary__c, 400));
            List<String> parts = partsByOrder.get(wo.Id);
            lines.add('    Parts used: ' + ((parts == null || parts.isEmpty()) ? 'none recorded' : String.join(parts, '; ')));
        }

        // 8. Pending tasks and scheduled visits
        List<Task> openTasks = [
            SELECT Subject, Status, ActivityDate, Owner.Name
            FROM Task
            WHERE WhatId = :c.Id AND IsClosed = false
            ORDER BY ActivityDate ASC NULLS LAST
            LIMIT 10
        ];
        Datetime rightNow = System.now();
        List<Event> visits = [
            SELECT Subject, StartDateTime, Owner.Name
            FROM Event
            WHERE WhatId = :c.Id AND StartDateTime >= :rightNow
            ORDER BY StartDateTime ASC
            LIMIT 5
        ];
        lines.add('');
        lines.add('PENDING TASKS AND SCHEDULED VISITS (' + (openTasks.size() + visits.size()) + '):');
        if (openTasks.isEmpty() && visits.isEmpty()) {
            lines.add('  none recorded');
        }
        for (Task t : openTasks) {
            lines.add('  Task: ' + nz(t.Subject) + ' | Status: ' + nz(t.Status)
                + ' | Due: ' + ((t.ActivityDate == null) ? 'no date' : String.valueOf(t.ActivityDate))
                + ' | Owner: ' + ((t.Owner == null) ? 'not set' : t.Owner.Name));
        }
        for (Event v : visits) {
            lines.add('  Scheduled visit: ' + nz(v.Subject) + ' | ' + v.StartDateTime.format('yyyy-MM-dd HH:mm')
                + ' | Owner: ' + ((v.Owner == null) ? 'not set' : v.Owner.Name));
        }

        // 9. Earlier cases on the same equipment (service history, repeat failures)
        if (c.AssetId != null) {
            List<Case> earlier = [
                SELECT CaseNumber, Subject, Status, CreatedDate, Error_Code__c, Resolution_Type__c, Resolution_Summary__c
                FROM Case
                WHERE AssetId = :c.AssetId AND Id != :c.Id AND CaseNumber < :c.CaseNumber
                ORDER BY CaseNumber DESC
                LIMIT 8
            ];
            lines.add('');
            lines.add('EARLIER CASES ON THIS EQUIPMENT (' + earlier.size() + '):');
            if (earlier.isEmpty()) {
                lines.add('  none, this is the first case recorded on this machine');
            }
            for (Case ec : earlier) {
                String sameCode = (c.Error_Code__c != null && ec.Error_Code__c == c.Error_Code__c)
                    ? ' [SAME ERROR CODE AS THIS CASE]' : '';
                lines.add('  ' + ec.CaseNumber + ' (' + ec.CreatedDate.format('yyyy-MM-dd') + '): ' + nz(ec.Subject)
                    + ' | Status: ' + nz(ec.Status)
                    + ' | Error code: ' + nz(ec.Error_Code__c)
                    + ' | Resolution: ' + nz(ec.Resolution_Type__c) + sameCode);
                if (String.isNotBlank(ec.Resolution_Summary__c)) {
                    lines.add('    Fix: ' + clip(ec.Resolution_Summary__c, 250));
                }
            }
        }

        return String.join(lines, '\n');
    }

    // ---------- Helpers ----------

    private static CaseLookup findCase(String term) {
        CaseLookup result = new CaseLookup();

        Boolean looksLikeId = (term.length() == 15 || term.length() == 18) && term.startsWith('500');
        if (looksLikeId) {
            try {
                Id parsed = Id.valueOf(term);
                List<Case> byId = [SELECT Id FROM Case WHERE Id = :parsed LIMIT 1];
                if (!byId.isEmpty()) {
                    result.caseId = byId[0].Id;
                    return result;
                }
            } catch (Exception e) {
                // not a valid ID, fall through to the case number search
            }
        }

        String digits = term.replaceAll('[^0-9]', '');
        if (String.isBlank(digits) || digits.length() > 15) {
            result.message = 'I could not find a case matching "' + term + '". Ask the user for the case number.';
            return result;
        }
        String pattern = '%' + digits;
        List<Case> matches = [
            SELECT Id, CaseNumber, Subject
            FROM Case
            WHERE CaseNumber LIKE :pattern
            ORDER BY CreatedDate DESC
            LIMIT 5
        ];
        if (matches.isEmpty()) {
            result.message = 'I could not find a case matching "' + term + '". Ask the user to check the case number.';
            return result;
        }
        Long wanted = Long.valueOf(digits);
        for (Case m : matches) {
            if (Long.valueOf(m.CaseNumber) == wanted) {
                result.caseId = m.Id;
                return result;
            }
        }
        if (matches.size() == 1) {
            result.caseId = matches[0].Id;
            return result;
        }
        List<String> options = new List<String>();
        for (Case m : matches) {
            options.add(m.CaseNumber + ' (' + nz(m.Subject) + ')');
        }
        result.message = 'Several cases match "' + term + '": ' + String.join(options, '; ') + '. Ask the user which one they mean.';
        return result;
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

    public class CaseLookup {
        public Id caseId;
        public String message;
    }

    public class ActionRequest {
        @InvocableVariable(label='Case Number or ID' required=true description='The case number (for example 00001026 or 1026) or the Salesforce ID of the case to summarize')
        public String caseNumberOrId;
    }
}

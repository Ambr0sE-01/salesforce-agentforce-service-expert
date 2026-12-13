public with sharing class ServiceOrderTrackingAction {

    // Used by the Order Tracking subagent in Service Expert.
    // Read-only. Order records are kept up to date by an external order system.
    // This action reads them and works out, with fixed rules:
    //   - the shipment status, carrier and tracking number,
    //   - the delivery commitment: on time, late by N days, or overdue by N days,
    //   - exceptions and delay reasons,
    //   - how fresh the data is (when the external system last updated the order).
    // Look up by order number, PO number or tracking number, or list a customer's recent orders.

    @InvocableMethod(
        label='Track Order'
        description='Returns the latest shipping status of an order: shipment details, delivery commitment, delays, exceptions, and how recently the data was updated. Look up by order number, PO number or tracking number, or give a customer account name to list its recent orders.'
    )
    public static List<String> track(List<ActionRequest> requests) {
        List<String> results = new List<String>();
        for (ActionRequest req : requests) {
            try {
                results.add(handle(req));
            } catch (Exception e) {
                results.add('Error tracking the order: ' + e.getMessage());
            }
        }
        return results;
    }

    private static String handle(ActionRequest req) {
        String term = clean(req.orderReference);
        String accountTerm = clean(req.accountName);
        if (term == null && accountTerm == null) {
            return 'Please give an order number, PO number, tracking number or the customer account name.';
        }

        List<Id> ids = new List<Id>();
        if (term != null) {
            ids = findIds(term);
            if (ids.isEmpty() && accountTerm == null) {
                return 'I could not find an order matching "' + term + '". Ask the user to check the order, PO or tracking number.';
            }
        }
        if (ids.isEmpty() && accountTerm != null) {
            String pattern = '%' + accountTerm + '%';
            for (Order o : [
                SELECT Id
                FROM Order
                WHERE Account.Name LIKE :pattern
                ORDER BY EffectiveDate DESC
                LIMIT 10
            ]) {
                ids.add(o.Id);
            }
            if (ids.isEmpty()) {
                return 'I could not find any orders for an account matching "' + accountTerm + '".';
            }
        }

        List<Order> orders = [
            SELECT Id, OrderNumber, PoNumber, Status, EffectiveDate, Description, Account.Name,
                   Shipment_Status__c, Carrier__c, Tracking_Number__c, Shipped_Date__c,
                   Expected_Delivery_Date__c, Actual_Delivery_Date__c, Delay_Reason__c,
                   Exception_Flag__c, Last_Synced__c
            FROM Order
            WHERE Id IN :ids
            ORDER BY EffectiveDate DESC, OrderNumber DESC
            LIMIT 10
        ];

        Date today = Date.today();
        if (orders.size() == 1) {
            return describe(orders[0], today);
        }

        List<String> lines = new List<String>();
        lines.add(orders.size() + ' orders found, newest first. Ask the user which one they want details for.');
        for (Order o : orders) {
            lines.add('  ' + o.OrderNumber + ' | PO ' + nz(o.PoNumber)
                + ' | ' + ((o.Account == null) ? 'no account' : o.Account.Name)
                + ' | Shipment: ' + nz(o.Shipment_Status__c)
                + ' | Promised: ' + dateText(o.Expected_Delivery_Date__c)
                + ' | ' + flagText(o, today));
        }
        return String.join(lines, '\n');
    }

    // ---------- One order in detail ----------

    private static String describe(Order o, Date today) {
        List<String> lines = new List<String>();
        lines.add('ORDER ' + o.OrderNumber + ' | PO: ' + nz(o.PoNumber)
            + ' | Customer: ' + ((o.Account == null) ? 'not set' : o.Account.Name)
            + ' | Ordered: ' + dateText(o.EffectiveDate));
        lines.add('Contents: ' + clip(o.Description, 300));
        lines.add('SHIPMENT: ' + nz(o.Shipment_Status__c)
            + ' | Carrier: ' + nz(o.Carrier__c)
            + ' | Tracking number: ' + nz(o.Tracking_Number__c)
            + ' | Shipped on: ' + dateText(o.Shipped_Date__c));
        lines.add('DELIVERY COMMITMENT: ' + deliveryText(o, today));

        List<String> problems = new List<String>();
        if (o.Exception_Flag__c) {
            problems.add('a shipping exception is flagged');
        }
        if (o.Shipment_Status__c == 'Exception') {
            problems.add('the shipment status is Exception');
        }
        if (isOverdue(o, today)) {
            problems.add('delivery is overdue');
        }
        if (String.isNotBlank(o.Delay_Reason__c)) {
            problems.add('reason given: ' + o.Delay_Reason__c);
        }
        lines.add('EXCEPTIONS AND DELAYS: ' + (problems.isEmpty() ? 'none' : String.join(problems, ' | ')));

        if (o.Last_Synced__c == null) {
            lines.add('DATA FRESHNESS: never updated by the order system, so this status may be unreliable.');
        } else {
            Long ageMs = System.now().getTime() - o.Last_Synced__c.getTime();
            Integer ageDays = (Integer) (ageMs / 86400000L);
            lines.add('DATA FRESHNESS: last updated by the order system on ' + o.Last_Synced__c.format('yyyy-MM-dd HH:mm')
                + ' (' + ageDays + ' days ago)'
                + ((ageDays > 2) ? '. THIS IS STALE: confirm with the order system before telling the customer.' : '.'));
        }
        return String.join(lines, '\n');
    }

    private static String deliveryText(Order o, Date today) {
        if (o.Actual_Delivery_Date__c != null) {
            if (o.Expected_Delivery_Date__c != null) {
                Integer diff = o.Expected_Delivery_Date__c.daysBetween(o.Actual_Delivery_Date__c);
                if (diff > 0) {
                    return 'Delivered on ' + String.valueOf(o.Actual_Delivery_Date__c) + ', ' + diff
                        + ' days late (promised ' + String.valueOf(o.Expected_Delivery_Date__c) + ').';
                }
                return 'Delivered on ' + String.valueOf(o.Actual_Delivery_Date__c) + ', on time or early (promised '
                    + String.valueOf(o.Expected_Delivery_Date__c) + ').';
            }
            return 'Delivered on ' + String.valueOf(o.Actual_Delivery_Date__c) + '. No promised date is recorded.';
        }
        if (o.Expected_Delivery_Date__c == null) {
            return 'Not delivered yet, and no delivery date has been promised.';
        }
        Integer daysLeft = today.daysBetween(o.Expected_Delivery_Date__c);
        if (daysLeft < 0) {
            return 'NOT DELIVERED and OVERDUE by ' + Math.abs(daysLeft) + ' days (promised '
                + String.valueOf(o.Expected_Delivery_Date__c) + ').';
        }
        if (daysLeft == 0) {
            return 'Not delivered yet. Promised for today.';
        }
        return 'Not delivered yet. Promised in ' + daysLeft + ' days (' + String.valueOf(o.Expected_Delivery_Date__c) + ').';
    }

    private static Boolean isOverdue(Order o, Date today) {
        return o.Actual_Delivery_Date__c == null
            && o.Expected_Delivery_Date__c != null
            && o.Expected_Delivery_Date__c < today;
    }

    private static String flagText(Order o, Date today) {
        if (o.Exception_Flag__c || o.Shipment_Status__c == 'Exception') {
            return 'EXCEPTION';
        }
        if (isOverdue(o, today)) {
            return 'OVERDUE by ' + o.Expected_Delivery_Date__c.daysBetween(today) + ' days';
        }
        if (o.Actual_Delivery_Date__c != null && o.Expected_Delivery_Date__c != null
            && o.Expected_Delivery_Date__c.daysBetween(o.Actual_Delivery_Date__c) > 0) {
            return 'delivered late';
        }
        if (o.Actual_Delivery_Date__c != null) {
            return 'delivered';
        }
        return 'on track';
    }

    // ---------- Finding orders ----------

    private static List<Id> findIds(String term) {
        List<Id> ids = new List<Id>();
        Boolean onlyDigits = term.replaceAll('[0-9]', '').length() == 0;
        if (onlyDigits && term.length() <= 15) {
            String pattern = '%' + term;
            Long wanted = Long.valueOf(term);
            for (Order o : [SELECT Id, OrderNumber FROM Order WHERE OrderNumber LIKE :pattern LIMIT 10]) {
                if (Long.valueOf(o.OrderNumber) == wanted) {
                    ids.add(o.Id);
                }
            }
        }
        if (ids.isEmpty()) {
            for (Order o : [
                SELECT Id
                FROM Order
                WHERE PoNumber = :term OR Tracking_Number__c = :term
                LIMIT 10
            ]) {
                ids.add(o.Id);
            }
        }
        return ids;
    }

    // ---------- Helpers ----------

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

    public class ActionRequest {
        @InvocableVariable(label='Order Reference' required=false description='Optional. An order number (for example 00000102 or 102), a PO number, or a tracking number.')
        public String orderReference;

        @InvocableVariable(label='Account Name' required=false description='Optional. A customer account name, used to list its recent orders when no order reference is given.')
        public String accountName;
    }
}

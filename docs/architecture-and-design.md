# Service Expert — Architecture & Design

## 1. Three-Layer Pattern

Every capability in Service Expert follows the same separation of concerns:

1. **Data Layer:** Standard and custom Salesforce objects hold normalized service records, equipment history, inventory, warranty terms, and synced order data.
2. **Deterministic Action Layer:** 7 read-only, `with sharing` `@InvocableMethod` Apex classes query related records, apply deterministic rules and arithmetic, cap response length, and return a structured plain-text digest.
3. **Agent Layer:** The Agentforce router delegates each user request to one of 6 specialized subagents based on subagent descriptions. Subagent and system instructions restrict the LLM to explaining only what the Apex action returns.

## 2. Data Model

### Extended Standard Objects
* **`Product2`:** Represents machine models and spare parts, distinguished by `Is_Spare_Part__c`.
* **`Asset`:** Anchors each physical machine to its cases, work orders, warranties, and part replacement history.
* **`Case` & `WorkOrder`:** Extended with error code, issue category, resolution type, resolution summary, repair type, labor hours, first-time-fix flag, and technician outcome.
* **`Order`:** Extended with 9 external shipping-sync fields—status, carrier, tracking number, shipped date, expected delivery date, actual delivery date, delay reason, exception flag, and last-synced timestamp.

### Custom Objects (8)
`Product Issue`, `Troubleshooting Guide`, `Troubleshooting Step`, `Part Usage History`, `Product Compatibility`, `Inventory`, `Warranty`, `Warranty Claim`.

### Security & Visibility
Access to all custom objects and fields is controlled through **5 modular Permission Sets** paired with `with sharing` Apex classes.

## 3. Shared Apex Design Patterns

All 7 invocable classes (`ServiceCaseContextAction`, `ServiceResolutionInsightsAction`, `ServiceEquipmentHistoryAction`, `ServicePartsRecommendationAction`, `ServiceWarrantyCheckAction`, `ServiceOrderTrackingAction`, `ServiceInsightsAction`) enforce five consistent rules:

* **Flexible lookup & disambiguation:** Accept record name, number, or ID, and ask the user to clarify when multiple records match.
* **Explicit empty states:** Return a plain "not found" or "not recorded" message so the agent never fabricates missing fields.
* **Payload capping:** Trim long related lists to stay within safe prompt token budgets.
* **Graceful exception handling:** Catch runtime errors and return readable diagnostic text.
* **Strict read-only execution:** Zero DML statements across all actions.

## 4. Warranty Evaluation Rules (`ServiceWarrantyCheckAction`)

Warranty eligibility is evaluated deterministically as of the **case open date**, applying a **worst-result-wins** policy across:
* Expired or voided warranty status (not eligible)
* Coverage type vs. requested labor or parts
* Consumable part exclusions
* Unlisted component checks (flagged for review)
* Required maintenance conditions
* Prior rejected claims for the same error code (flagged for review)

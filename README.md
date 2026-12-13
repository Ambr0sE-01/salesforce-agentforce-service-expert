# Agentforce Service Expert

A multi-agent **Salesforce Agentforce** assistant engineered for field-service and technical support teams. It covers **12 end-to-end service capabilities** across **6 specialized subagents**—ranging from case summarization and evidence-ranked repair guidance to warranty eligibility, order tracking, and executive service insights.

> **Demo:** _[Add link to your 60-second LinkedIn / Loom walkthrough here]_

---

## Why This Architecture Matters

Large language models excel at routing intent and summarizing context, but they are unreliable at arithmetic, multi-object aggregations, and strict business-rule enforcement. Asking an LLM to evaluate warranty terms or rank error codes directly from raw CRM records invites silent hallucinations.

**Service Expert** solves this with a strict **3-layer separation**:

```mermaid
flowchart TD
    U[Service Rep / Manager Query] --> R[Agentforce Router]
    R --> S1[Case Support Subagent]
    R --> S2[Equipment & Product Subagent]
    R --> S3[Spare Parts Subagent]
    R --> S4[Warranty Subagent]
    R --> S5[Order Tracking Subagent]
    R --> S6[Service Insights Subagent]

    S1 --> A1[ServiceCaseContextAction]
    S1 --> A2[ServiceResolutionInsightsAction]
    S2 --> A3[ServiceEquipmentHistoryAction]
    S2 --> A2
    S3 --> A4[ServicePartsRecommendationAction]
    S4 --> A5[ServiceWarrantyCheckAction]
    S5 --> A6[ServiceOrderTrackingAction]
    S6 --> A7[ServiceInsightsAction]

    A1 & A2 & A3 & A4 & A5 & A6 & A7 --> D[(Deterministic Apex Layer<br/>with sharing • Read-Only • Plain-Text Digest)]
    D --> DB[(Salesforce Data Model<br/>Standard + 8 Custom Objects • 5 Permission Sets)]
```

1. **Data Layer:** Standard and custom objects store normalized service history, compatibility, inventory, warranty terms, and ERP shipping-sync fields.
2. **Deterministic Action Layer:** 7 read-only, `with sharing` `@InvocableMethod` Apex classes query related records, run all counting/ranking/eligibility rules in code, cap payload size, and return a grounded plain-text digest.
3. **Agent Layer:** A router delegates to 6 scoped subagents with strict read-only guardrails. The LLM never guesses—missing values are explicitly returned and stated as **"not recorded."**

---

## 12 Capabilities & Routing Map

| # | Capability | Subagent | Invocable Action | Apex Class |
| :- | :--- | :--- | :--- | :--- |
| 1 | Summarize service cases | Case Support | `Get Case Context` | `ServiceCaseContextAction` |
| 2 | Suggest troubleshooting steps | Case Support | `Get Case Context` + `Get Resolution Insights` | `ServiceCaseContextAction`, `ServiceResolutionInsightsAction` |
| 3 | Provide approved troubleshooting guides | Case Support | `Get Resolution Insights` | `ServiceResolutionInsightsAction` |
| 4 | Recommend repair steps | Case Support | `Get Case Context` + `Get Resolution Insights` | `ServiceCaseContextAction`, `ServiceResolutionInsightsAction` |
| 5 | Summarize equipment history | Equipment & Product | `Get Equipment History` | `ServiceEquipmentHistoryAction` |
| 6 | Product-level troubleshooting | Equipment & Product | `Get Resolution Insights` | `ServiceResolutionInsightsAction` |
| 7 | Recommend spare parts (stock & lead time) | Spare Parts | `Get Parts Recommendation` | `ServicePartsRecommendationAction` |
| 8 | Evaluate warranty eligibility | Warranty | `Check Warranty` | `ServiceWarrantyCheckAction` |
| 9 | Track orders, delays & exceptions | Order Tracking | `Track Order` | `ServiceOrderTrackingAction` |
| 10 | Analyze cross-case service trends | Service Insights | `Get Service Insights` (`focus=trends`) | `ServiceInsightsAction` |
| 11 | Identify top product issues | Service Insights | `Get Service Insights` (`focus=product_issues`) | `ServiceInsightsAction` |
| 12 | Generate operational improvement insights | Service Insights | `Get Service Insights` (`focus=improvements`) | `ServiceInsightsAction` |

---

## Data Model & Security

* **Extended Standard Objects:**
  * `Product2`: Distinguishes machine models from spare parts (`Is_Spare_Part__c`).
  * `Asset`: Physical equipment anchor linking cases, work orders, warranties, and part replacements.
  * `Case` & `WorkOrder`: Extended with error code, issue category, resolution type/summary, repair type, labor hours, first-time-fix flag, and technician outcome.
  * `Order`: Extended with 9 external shipping-sync fields (status, carrier, tracking number, shipped/expected/actual delivery dates, delay reason, exception flag, and last-synced timestamp).
* **Custom Objects (8):** `Product Issue`, `Troubleshooting Guide`, `Troubleshooting Step`, `Part Usage History`, `Product Compatibility`, `Inventory`, `Warranty`, `Warranty Claim`.
* **Access Governance:** Enforced via **5 modular Permission Sets** paired with `with sharing` Apex classes so every action respects Salesforce object/field security and sharing rules.

---

## Key Engineering Guardrails

* **Zero Hallucination Fallback:** Every Apex class accepts lookup by name, number, or ID, prompts for disambiguation on multiple matches, and returns an explicit empty-state message when no record exists.
* **Worst-Case Warranty Rule:** Evaluates coverage as of the case open date across expiration/void status, labor vs. parts coverage, consumable exclusions, unlisted components, maintenance conditions, and prior rejected claims—always surfacing the strictest outcome.
* **Data Freshness Awareness:** Order Tracking calculates staleness from `Last Synced` and automatically instructs users to verify with the upstream order system when sync timestamps age out.
* **Strict Read-Only Enforcement:** Actions never perform DML; mutation requests (e.g., *"Cancel PO-VER-3301"*) are refused cleanly at the agent layer.

---

## Lessons Learned From Testing

* **Compiling clean is not working:** Apex compilation passed, yet testing with realistic records caught subtle domain bugs—such as a `"coolant pump seal"` being misclassified under consumable exclusions—which led to tighter rule logic.
* **Permission Sets first:** Custom fields created for Agentforce actions remain invisible to both users and `with sharing` queries until explicitly granted via Permission Sets.
* **Trace-driven debugging:** Validating negative scenarios (non-existent orders, ambiguous lookups, stale sync timestamps, mutation attempts) inside Agentforce Preview's **Trace** tab was essential to verify that the LLM faithfully echoed the Apex digest rather than improvising.

---

## Repository Structure

```text
├── docs/
│   ├── architecture-and-design.md   # Deep dive into layers, classes, and subagent instructions
│   ├── data-model.md                # Object and relationship reference
│   └── test-matrix.md               # Positive, negative, and guardrail test cases
├── force-app/main/default/
│   ├── classes/                     # 7 Service*Action Apex classes
│   ├── objects/                     # Custom objects and custom fields on standard objects
│   └── permissionsets/              # 5 custom Permission Sets
└── sample-data/                     # Synthetic test records (no real customer/org data)
```

---

## Author

**Tuhin Paul** — Salesforce Certified Platform Developer I (PD1) | Salesforce Administrator & Consultant  
[LinkedIn](https://www.linkedin.com/in/tuhin-paul-840a6b21a/)

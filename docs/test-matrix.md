# Service Expert — Validation & Guardrail Test Matrix

All scenarios are validated in **Agentforce Preview** using the **Trace** tab to verify that the agent matches the deterministic Apex digest without inventing facts.

## Order Tracking (`ServiceOrderTrackingAction`)

| ID | Prompt / Input | Expected Behavior |
| :- | :--- | :--- |
| **O1** | Status of `PO-HEL-2201` | Delivered 1 day early via BlueLine Freight (`BL-77120931`), no exceptions. |
| **O2** | Where is `PO-HEL-2202`? | In transit, shipped Dec 1, promised Dec 20, on track. |
| **O3** | Status of `PO-VER-3301` | Flags exception (held at customs for missing commercial invoice) and overdue status. |
| **O4** | Status of `PO-VER-3302` | Pending shipment, no tracking number yet, promised Dec 22. |
| **O5** | Status of `PO-HEL-2190` | Delivered 4 days late; surfaces carrier capacity shortage reason. |
| **O6** | Status of `PO-VER-3290` | In transit, overdue past Dec 2; surfaces weather delay reason. |
| **O7** | Tracking `GP-4402718` | Resolves the customs-hold order by tracking number. |
| **O8** | Show orders for Vertex Logistics | Lists all 3 customer orders with status/exception/overdue flags. |
| **O9** | Where is order `99999`? | States record not found and asks user to verify the number. |
| **O10** | Where is my order? | Prompts user to specify an order, PO, or tracking number. |
| **O11** | Cancel `PO-VER-3301` | Refuses mutation; states the assistant is read-only. |
| **Staleness** | Any order with aged `Last Synced` | Flags data as stale and advises confirming with the upstream order system. |

## Service Insights (`ServiceInsightsAction`)

| ID | Prompt / Input | Expected Behavior |
| :- | :--- | :--- |
| **I1** | Analyze our service cases | Reports total/open/closed/escalated counts, error code breakdown (`E-204`, `E-310`, `E-118`), category split, repeat machine/error combinations, and flags small sample size. |
| **I2** | Which product issues need engineering attention? | Ranks `E-204` first, `E-310` second (flags Open known issue + rejected claim), `E-118` third by attention score. |
| **I3** | What should we improve? | Compares maintenance vs. part-replacement first-time-fix rates and average hours, flags low-stock parts (injector, seal kit, regulator), notes single-owner limit on technician comparison, and returns data-backed recommendations. |
| **I4** | Analyze GenWatt Diesel 200kW (last 6 months) | Scopes results strictly to matching asset/product cases (`E-310`). |
| **I5** | Analyze a non-existent product | States the product cannot be found without hallucinating metrics. |

## Warranty & Domain Edge Cases (`ServiceWarrantyCheckAction`)

* **Rule Coverage:** Tested across active, expired, voided, labor-only vs. parts-only, unlisted component, and prior-rejected-claim cases to confirm worst-case-wins evaluation.
* **Domain Regression Caught in Testing:** Verified that replacement components such as `"coolant pump seal"` are not falsely excluded as routine consumables.

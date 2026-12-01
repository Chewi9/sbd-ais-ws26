# Exercise 8

## 1. My Decision
I chose **Architecture B (Alert early, correct later)** using a 30-second watermark and update output mode:

```python
def start_query():
    records = read_stream().withWatermark("event_time", "30 seconds")
    return write_alerts(crash_report(records), mode="update")
```

---
#### Why not others?
* Architecture A (30-second watermark, append mode) fixes the report accuracy for the operations team, but makes every alert wait 30 seconds, breaking the on-call engineer's 20 second limit.

* Architecture C (Lambda) requires maintaining two separate pipelines and lets live alerts and the final batch report disagree.
---

---
#### Why B?
* Architecture B (Alert early, correct later) serves both teams with a single stream: **mode:"update"** sends an alert where a user exceeds 2 crashes in a 10-second interval, while the 30-second watermark keeps the interval open in state so late records update the count and emit a revised alert.
---

---
#### What it costs
* **Who waits:** The on-call engineer does not wait: the alert goes out as soon as the 3rd crash is seen. The operations team waits: their counts are only final about 30s after an interval ends, when the late records have arrived.

* **What every reader of crash_alerts must do:** Because crash_alerts receives multiple messages per *(interval, user)* key, every consumer must handle repeated keys.

* **Can alerts and report disagree?** Yes, if a user has 3 crashes on time and a 4th arrives 20 seconds late, the on-call engineer is paged with count 3 while operations report eventually shows 4. The set of alerted problems matches once late records arrive.
---

## 2. My query in Spark
Spark runs the query as a continuous loop of micro-batches: each micro-batch reads new offsets from Kafka, updates the per-interval and user crash counts in its state store, writes changed rows to crash_alerts, and saves its progress in the checkpoint.


### **Query runs and checkpoint** (*ui-runs.png*)
![Completed Streaming Queries](ui-runs.png)


* **ID vs Run ID** Both runs share the exact same **ID**, which identifies the logical streaming query tied to the checkpoint directory, while each execution gets a different **Run ID**.

* **What the restart reused:** From the checkpoint, the restarted query reused both the **kafka source offsets** and the **state store snapshots**.

* **Which architecture of Exercise 7 the checkpoint behaves like:** It behaves like Architecture A from Exercise 7. Spark writes alerts to Kafka first and updates the checkpoint afterward. Because the simulated crash occurs right in between, the restarted run re-processes that last micro-batch and writes duplicate alerts.


### Alert delay and watermark (*ui-delay.png*)
![Batch Duration and Global Watermark Gap](ui-delay.png)


* **Why the alert delay is what it is:** A micro-batch takes about 1.5s. In update mode the alert is sent in the same micro-batch where the 3rd crash appears, so most alerts go out right away. The slow ones are problems whose 3rd crash was a late record: it arrives after the interval ended, so the alert cannot go out earlier. The watermark gap, that is around 30 seconds, adds no delay in update mode; it only decides how long Spark keeps the state.


### State and late rows (*ui-state(1), (2)*)
![State Rows](ui-state%20(1).png)
![Late Rows Dropped](ui-state%20(2).png)


* **What the query keeps and loses:** It keeps about 2,000 state rows: one counter per user and interval, also the ones with only 1 or 2 crashes. The number grows and drops about every 10 s, when an interval falls behind the watermark. Late rows dropped: 0, because the 30 s watermark covers the maximum delay. The price is memory: each interval stays in state 30 s longer.


## 3. The pager

```python
def pager(messages):
    paged = {}
    for key, count in messages:
        if key not in paged:
            paged[key] = count
    return paged
```


* **What did it ignore in your run and why does your architecture produce those messages?** Of the 770 messages in the crash_alerts, the pager ignored 145 and paged 625.
    -  6 were **repeats**: Spark had written a micro-barch to Kafka, crashed before saving it in the checkpoing, and wrote it again after the restart.
    - 139 were **updates**: in update mode, Spark sends a new version every time a count changes.

* **What would the on-call engineer get without its `if`?** One page per message: 770 pages instead of 625. The same incident would be paged again every time its count changes and again after the Spark restart.


## 4. The output of `check_all`
```
 1 s  query started; writing 2,000 live records/s into `logs`
         watch it in the Spark UI (http://localhost:4040 -> Structured Streaming) and the topic crash_alerts in Kafka UI
   47 s  the query stopped right after writing alerts (simulated crash)
   49 s  query restarted from its checkpoint
  131 s  260,000 records written (13,015 late); waiting until the query has processed them

THE CHECK: 260,000 log records in 130 s, 13,015 of them late (by up to 30 s);
           your query was stopped once and restarted from its checkpoint.
THE TRUTH: 625 problems (a user with more than 2 severe crashes in one 10-second interval) in 8 intervals,
           counted over every record written, late ones included.

ON-CALL ENGINEER: a page at most 20 s after the interval ends, for 95 % of the problems
  delay of the page after the interval ends             p50 0.0 s · p95 15.1 s        MET
  problems paged                                        625 of 625 (100.0 %)
  messages in crash_alerts → pages                      770 → 625
    ignored: repeats (written again after the restart)  6
    ignored: updates (a new count, same problem)        139

OPERATIONS TEAM: a correct report, at least 99 % of the rows right, late records included
  rows correct (right problem, right count)             625 of 625 (100.0 %)          MET
    missing: a problem not in the report                0
    wrong count                                         0
    extra: in the report, but not a problem             0
  read from                                             ops_view(messages)

RESULT: on-call engineer served (p95 15.1 s, needs ≤ 20 s) · operations team served (100.0 % correct, needs ≥ 99 %)
```
# Exercise 8

## 1. My Decision
I chose **Architecture B (Aler early, correct later)** using a 30-second watermark and update output mode:

```python
def start_query():
    records = read_stream().withWatermark("event_time", "30 seconds")
    return write_alerts(crash_report(records), mode="update")
```

---
#### Why not others
* Architecture A (30-second watermark, append mode) fixes the report accuracy for the operations team, but makes every alert wait 30 seconds, breaking the on-call engineer's 20 second limit.

* Architecture B (Aler early, correct later) serves both teams with a single stream: **mode:"update"** sends an alert where a user exceeds 2 crashes in a 10-second interval, while the 30-second watermark keeps the interval open in state so late records update the count and emit a revised alert.

* Architecture C (Lambda) requires maintaininig two separate pipelines and lets live alerts and the final batch report disagree temporarily.
---

---
#### What it costs
* **Who waits:** Neither team waits for a 30-second delay before seeing data, the on-call engineer get paged inmediately, while the operations team's view converges to the final count as late records arrive within 30 seconds.

* **What every reader of crash_alerts must do:** Because crash_alerts receives multiple messages per *(interval, user)* key, every consumer must handle repeated keys.

* **Can alerts and report disagree?** Yes, if a user has 3 crashes on time and a 4th arrives 20 seconds late, the on-call engineer is paged with count 3 while operations report eventually shows 4. The set of alerted problems matches once late records arrive.
---

## 2. My query in Spark
Spark runs the query as a continuous loop of micro-batches: each micro-batch reads new offsets from Kafka, updates the per-interval and user crash counts in its state store, writes changed rows to crash_alerts, and saves its progress in the checkpoint.


### **Query runs and checkpoint** (*ui-runs.png*)
![Completed Streaming Queries](ui-runs.png)


* **ID vs Run ID** Both runs share the exact same **ID**, which identifies the logical streaming query tied to the checkpoint directory, while each execution gets a different **Run ID**.

* **What the restart reused:** From the checkpoint, the restarted quert reused both the **kafka source offsets** and the **state store snapshots**.

* **Which architecture of Exercise 7 the checkpoint behaves like:** It behaves like Architecture A from Exercise 7. Spark writes alerts to Kafka first and updates the checkpoint afterward. Because the simulated crash occurs right in between, the restarted run re-processes that last micro-batch and writes duplicate alerts.


### Alert delay and watermark (*ui-delay.png*)
![Batch Duration and Global Wakermark Gap](ui-delay.png)


* **Why the alert delay is what it is:** Each micro-batch takes around 1.5 seconds to process, and global watermark gap stays steady around 30 seconds behind event time. Even though the watermark lags around 30 seconds behind event time, *update* mode does not hold rows until the watermark passes the interval, keeping p95 well under 20 seconds.


### State and late rows (*ui-state(1), (2)*)
![State Rows](ui-state%20(1).png)
![Late Rows Dropped](ui-state%20(2).png)


* **What the query keeps and loses:** Spark keeps active crash counters in state for all windows within the 30-second watermark. Because the 30 seconds matches the maximum arrival delay of offline phone logs, the query loses approximately 0 rows.


## 3. The pager

```python
def pager(messages):
    paged = {}
    for key, count in messages:
        if key not in paged:
            paged[key] = count
    return paged
```


* **What did it ignore in your run and why does your architecture produce those messages?** In architecture B, pager ignored the [X] repeats and [Y] updates. [X] are re-sent when Spark restarted after the simulated crash and re-ran the uncommited micro-batch. [Y] updates are sent by **mode="update"** whenever a late crash arrived within 30 seconds and incremented and already alerted users count.

* **What would the on-call engineer get without its `if`?** Without *if key not in paged*, the engineer would be paged multiple times for the exact same incident, once at 3 crashes, again if a 4th late crash arrived, and again after the Spark restart.


## 4. The output of `check_all`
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
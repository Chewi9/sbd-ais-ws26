# Exercise 9. The dashboard, on demand

## Part 1. My Design

I chose **Architecture B**: do the work in advance, inside the single table `logs`. I use ingestion transforms, an inverted index on `severe_crash` and a star-tree index.

```python
schema = copy.deepcopy(SCHEMA)
schema["dimensionFieldSpecs"].extend([INTERVAL_START, SEVERE_CRASH])

logs = realtime_table(schema)
logs["ingestionConfig"] = {"transformConfigs": TRANSFORMS}
logs["tableIndexConfig"]["starTreeIndexConfigs"] = [STAR_TREE]
logs["tableIndexConfig"]["invertedIndexColumns"] = ["severe_crash"]
```

* **Crash report**: in the example, Pinot had to read the text of about 2 million logs to find only about 6,600 severe crashes. That is a lot of work to find very few rows. In my design, the **transforms** decide if a log is a severe crash only once, when the log arrives from Kafka, and not again every time a screen refreshes. The **inverted index** on `severe_crash` works like the index of a book, so Pinot goes straight to the rows with `severe_crash = 1`. The **star-tree** keeps the counts already calculated, but only for sealed segments, which are the ones already saved on disk.

* **Error rate**: this panel has no filter, it just has to count all the records per interval and status. Counting 2 million records on every refresh is too slow. With the **transforms** and the **star-tree**, the counts are calculated in advance when a segment is sealed, so each refresh only reads a few ready-made numbers. The 4 segments that are still being filled are not covered by the star-tree, so they are read row by row. That is why this panel touches 120,216 records per query.

* **Alternatives I rejected and why**:
    * **Architecture A, indexes on the raw records**: an index helps to find rows, but it does not count them. I saw this in the example, which has no index. The error rate touched 2,000,000 records per query, its p95 was 5,004 ms and 71 of 81 answers failed or took more than 5 seconds. An index would not have helped, because the error rate has no filter to speed up. It would still read every record on each refresh and fail the Scales requirement.
    * **Architecture C, a second table `logs_rollup`**: it would probably also work, but it needs a second table, Pinot has to read the topic twice, and the rollup table does not keep the raw records. A new panel next month would need a new schema and a new read of the topic, while in B the raw columns stay in `logs`.

* **What it costs**:
    * **Storage**: one table with 2,240,000 rows that takes 447 MB in sealed segments. The example, without any index, took 425 MB for 2,120,000 rows. That is about 200 bytes per row in both cases, so the extra storage is small. The real costs are some CPU work when a segment is sealed and some memory for the inverted index in the segments still being filled.


    * **If the team wants a new panel next month**, for example crashes of any severity: the question can be asked right away on the raw columns `content` and `severity`, but Pinot would read every row, so it would be slow and would fail Fast and Scales. To make it fast, I would add a new column with its own transform and change the star-tree. The records already read would get the default value in the new column, so the old segments would have to be reloaded or the topic read again. This is because a transform only runs when a record is written.



## Part 2. Inside Pinot

#### Query work comparison

The same panel, the crash report, in two versions. Both give the same rows, but they do the work in different places.

**Example version**: it looks for the crashes with a regex over the text of every log, when the screen asks.

```sql
SELECT FLOOR("timestamp" / 10000) * 10000 AS interval_start, user_id, COUNT(*) AS crash_count
FROM logs
WHERE REGEXP_LIKE(content, '(?i)crash') AND severity IN ('High', 'Critical')
GROUP BY interval_start, user_id
HAVING COUNT(*) > 2
LIMIT 100000
```

**My version**: it uses `severe_crash` and `interval_start`, two columns that Pinot calculated once when it read each record from Kafka.

```sql
SELECT interval_start, user_id, COUNT(*) AS crash_count
FROM logs
WHERE severe_crash = 1
GROUP BY interval_start, user_id
HAVING COUNT(*) > 2
LIMIT 100000
```

![ui-stats](ui-stats.png)
![ui-stats](ui-stats(2).png)
*My version, in the Query Console.*

![ui-stats-example](ui-stats-example.png)
*The example's version, run on the same table.*

* **How much less work the faster panel does**, measured by `check_all` with one query alone:

| | Example, no index | My design |
|---|---|---|
| Records touched per query | 2,039,994 | 10,134, about 200 times fewer |
| Values scanned to find the rows | 2,033,376 | 0 |
| Time per answer | 1,767 ms | 74 ms |

In the Query Console, my version scanned 14,165 docs out of 2,240,000 in 90 ms. It scanned 0 values in the filter and 35,702 values after the filter.

The example's version, run on the same table, scanned 14,680 docs but needed 2,312,671 values scanned in the filter and took 4,447 ms.

That is about 50 times slower, and the work to find the rows goes from 2.3 million values to 0. The numbers are a bit different from `check_all` because they come from different runs and the table has grown to 2,240,000 rows.

#### Execution plan
![ui-plan](ui-plan.png)

The plan comes from running `EXPLAIN PLAN FOR` followed by my crash report query in the Query Console:

```sql
EXPLAIN PLAN FOR
SELECT interval_start, user_id, COUNT(*) AS crash_count
FROM logs
WHERE severe_crash = 1
GROUP BY interval_start, user_id
HAVING COUNT(*) > 2
LIMIT 100000
```

* **Which operator finds and counts the rows**: reading the plan from the bottom up, the operator that finds the rows is **FILTER_INVERTED_INDEX**. It uses the inverted index on `severe_crash` to go straight to the rows with `severe_crash = 1`, without looking at the rest. Then **DOC_ID_SET** and **PROJECT** take the columns `user_id` and `interval_start`, and **GROUP_BY** counts the rows of each group. **COMBINE_GROUP_BY** joins the partial results and **BROKER_REDUCE** applies the condition `HAVING count(*) > 2`.

* The plan shows the 4 segments that are still being filled, where Pinot keeps the inverted index up to date while it reads. The other 20 segments are sealed and have the star-tree, which is built when a segment is sealed. The `EXPLAIN` of this Pinot version does not list them, so I cannot show their operator in the screenshot.

#### Segment metadata and Kafka offsets
![ui-segment](ui-segment.png)

Screenshot of the Metadata box of a sealed segment, found in Cluster Manager, then `logs_REALTIME`, then `logs__0__0__...`. It shows `segment.realtime.startOffset` = 0 and `segment.realtime.endOffset` = 100000, which are the Kafka offsets that the segment holds.

* **Where Pinot remembers how far it has read the topic**: Pinot does not use a Kafka consumer group. Each sealed segment saves the exact Kafka offsets it holds in its own metadata. If Pinot restarts, it continues from the `endOffset` of the last sealed segment and reads again the data that was not sealed yet. This works like Architecture B from Exercise 7, where the storage files record what has already been saved.

* **Late records without a watermark, compared with Exercise 8**: in Exercise 8, Spark kept each window open for 30 seconds, which is the watermark, to wait for late records before treating the window as final. In Pinot, the query runs when the screen asks, over the rows that are in the table at that moment. A late record is just one more row and it is counted the next time a screen refreshes. This has two costs. First, an interval already shown on a screen can still change when a late record arrives, because nothing says it is final. Second, the calculation is repeated on every refresh, which is why the star-tree is needed to stay fast with only 2 CPU cores.



## Part 3. Output of check_all
```
tables logs created; Pinot reads the topic `logs` (2,120,000 records) into them
  ...   0 s  records read: logs: starting
  ...  16 s  records read: logs: 400,000
  ...  31 s  records read: logs: 893,809
  ...  47 s  records read: logs: 1,600,000
  ...  63 s  records read: logs: 2,000,000
  ... all of the topic read after 71 s
   76 s  writing 2,000 live records/s into `logs` for 60 s; from 5 s on, 50 screens refresh the dashboard every 5 s (10 refreshes/s, both panels)
  126 s  450 dashboard refreshes done; waiting for the last answers
  136 s  120,000 live records written (6,018 late); waiting until Pinot has read them

THE CHECK: Pinot read the topic (2,120,000 records before the check) into logs in 71 s;
           then 120,000 live records in 60 s, 6,018 of them late (by up to 30 s),
           while 50 screens refreshed the dashboard every 5 s (10 refreshes/s, both panels).
THE TRUTH: counted over every live record written, late ones included, in 5 complete 10-second intervals:
           143 problems (crash report) and 15 rows (error rate).

FAST: each panel answers in at most 100 ms (p95), at 10 refreshes/s
  crash report: time per answer, 50 screens refreshing      p50 15 ms · p95 33 ms             MET
    time per answer alone (one query, nothing else running) 74 ms
  error rate: time per answer, 50 screens refreshing        p50 9 ms · p95 19 ms              MET
    time per answer alone (one query, nothing else running) 16 ms

SCALES: each panel touches at most 1,000,000 records per query (scanned to find the rows + read),
        so that it stays fast when the log grows
  crash report: records touched per query                   10,134                            MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           10,134
    values read to count them (aggregate)                   27,640
  error rate: records touched per query                     120,216                           MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           120,216
    values read to count them (aggregate)                   240,648

FRESH: a record counts on the dashboard at most 5 s after it was written (p95)
  delay until a live record counts (error rate)             p50 0.0 s · p95 0.1 s             MET

CORRECT: at least 99 % of the rows of each panel right, late records included
  crash report: rows right                                  143 of 143 (100.0 %)              MET
  error rate: rows right                                    15 of 15 (100.0 %)                MET

NEW QUESTIONS: answered from the table `logs` within 5 s, without changing any table
  what happened to one user? (their last 20 failures)       15 ms                             MET
  which IP addresses caused the most vulnerability alerts?  1,138 ms                          MET

COST: what the tables store
  logs: rows                                                2,240,000
  logs: size of its sealed segments                         447 MB

RESULT: fast · scales · fresh · correct · new questions answered

```
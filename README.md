# sysbench vector search benchmark for MariaDB

`vector_search.lua` is a [sysbench](https://github.com/akopytov/sysbench) script that measures
the **performance** and **recall** of MariaDB vector search (`VECTOR` type and `VECTOR INDEX`,
which MariaDB implements as an MHNSW graph).

It answers three questions:

1. How fast is approximate nearest-neighbour (ANN) search under concurrency? (`run`)
2. How accurate is it compared with an exact brute-force search? (`recall`)
3. How do `mhnsw_ef_search`, `M`, dimensions, data size and concurrent writes change the
   balance between speed and accuracy?

## Glossary

| Term | Meaning |
|------|---------|
| **Vector / embedding** | A fixed-length list of numbers (`--dimensions` values) that represents an item, such as a sentence or an image. Similar items have vectors that are close to each other. Stored in a `VECTOR(n)` column. |
| **Dimensions** | Number of values in each vector (for example 128, 768 or 1536). More dimensions mean more data per row and more work per distance calculation. |
| **Distance** | How far apart two vectors are. **Euclidean** is the straight-line distance. **Cosine** compares only the direction of the vectors, not their length. A smaller distance means more similar. |
| **Nearest-neighbour search (k-NN)** | Finding the `k` vectors in a table that are closest to a query vector: `ORDER BY VEC_DISTANCE_...(v, query) LIMIT k`. |
| **k** | The number of neighbours a search returns, the `LIMIT` of the query (`--k`). |
| **Exact search (brute force)** | Computes the distance to every row and sorts them. Always correct but slow, since its cost grows with the table size. The script uses it as the ground truth (`IGNORE INDEX (vidx)`). |
| **ANN (approximate nearest neighbour)** | A search that uses an index to look at only a small part of the data. Much faster than exact search, but it can miss some of the true nearest neighbours. |
| **HNSW / MHNSW** | *Hierarchical Navigable Small World*: a graph index in which each vector is linked to some of its neighbours, over several layers. A search starts at the top layer and walks the graph towards the query. MHNSW is MariaDB's implementation, used by `VECTOR INDEX`. |
| **M** | Maximum number of links each node keeps to its neighbours in the graph (`--m`, `M=` in the index definition). Higher M gives better recall but a larger index, slower builds and slower writes. |
| **ef_search** | Size of the candidate list kept while walking the graph during a search (`mhnsw_ef_search`, `--ef-search`). A larger value explores more of the graph: better recall, but slower searches. MariaDB uses at least `k` candidates, so values below `k` behave like `k`. This is the main speed/accuracy trade-off at query time. |
| **Recall@k** | Out of the `k` true nearest neighbours (from exact search), the fraction the ANN search returned. 1.0 means the ANN result is perfect, 0.9 means 9 out of 10 neighbours were found. Order within the top k does not matter. |
| **min (recall)** | Recall of the worst single query in the set. Shows outliers that the average hides. |
| **Filtered search** | An ANN search with an additional `WHERE` condition (here `WHERE grp = ?`). Rows that fail the condition are skipped, which can lower recall or force the search to explore more of the graph. |
| **Cluster / grp** | The generated data is drawn around `--clusters` centres. `grp` stores the cluster of each row and is used for filtered searches. |
| **Cluster spread** | How far points lie from their cluster centre (`--cluster-spread`). A larger spread makes clusters overlap and the search harder. |
| **QPS** | Queries (searches) per second. |
| **p95 / p99** | 95th / 99th percentile latency: 95% (or 99%) of the queries were faster than this value. |
| **MHNSW cache** | Memory where MariaDB keeps the graph for fast searches (`mhnsw_max_cache_size`). If the graph does not fit, performance drops sharply. |
| **Event** | One sysbench unit of work. In `run`, an event is the set of searches and writes given by `--searches`, `--filtered-searches`, `--inserts`, `--updates` and `--deletes`. |

## Requirements

- MariaDB **11.7 or later** (tested with 12.3.4)
- sysbench **1.0.x** with the MySQL driver (tested with 1.0.20)
- A database and a user that can create tables, for example:

```sql
CREATE DATABASE sbtest;
CREATE USER sb@localhost IDENTIFIED BY 'sb';
GRANT ALL ON sbtest.* TO sb@localhost;
```

## Commands

| Command   | Threads  | Description |
|-----------|----------|-------------|
| `prepare` | parallel | Creates tables `sbvec1..N`, loads generated vectors and builds the vector index. |
| `run`     | parallel | Timed workload: ANN searches, optionally filtered searches and writes, and optionally sampled recall. |
| `recall`  | 1        | Measures recall@k, latency and QPS for each `mhnsw_ef_search` value in a list. |
| `cleanup` | 1        | Drops the tables. |

Table layout:

```sql
CREATE TABLE sbvecN (
  id  INT UNSIGNED NOT NULL AUTO_INCREMENT,
  grp INT UNSIGNED NOT NULL DEFAULT 0,          -- cluster the vector belongs to
  v   VECTOR(<dimensions>) NOT NULL,
  PRIMARY KEY (id),
  KEY k_grp (grp),
  VECTOR INDEX vidx (v) M=<m> DISTANCE=<distance>
) ENGINE=<engine>;
```

Search queries:

```sql
-- ANN (uses vidx)
SELECT id FROM sbvecN ORDER BY VEC_DISTANCE_EUCLIDEAN(v, VEC_FromText('[...]')) LIMIT k;
-- exact (ground truth, full scan)
SELECT id FROM sbvecN IGNORE INDEX (vidx) ORDER BY VEC_DISTANCE_EUCLIDEAN(v, VEC_FromText('[...]')) LIMIT k;
```

## Quick start

Define the connection and data options once. **Use the same data options for every command**:
see [Data generation](#data-generation).

```bash
CONN="--db-driver=mysql --mysql-host=127.0.0.1 --mysql-user=sb --mysql-password=sb --mysql-db=sbtest"
DATA="--tables=4 --table-size=100000 --dimensions=128"

# 1. load the data (one thread per table is the most useful parallelism)
sysbench vector_search.lua $CONN $DATA --threads=4 prepare

# 2. measure recall and single-thread latency for several ef_search values
sysbench vector_search.lua $CONN $DATA --recall-queries=200 \
    --ef-search-list=10,20,40,80,160,320 recall

# 3. measure throughput under concurrency
sysbench vector_search.lua $CONN $DATA --threads=16 --time=60 \
    --report-interval=10 --ef-search=40 run

# 4. drop the tables
sysbench vector_search.lua $CONN $DATA cleanup
```

Use `--mysql-socket=/path/to/mysql.sock` instead of `--mysql-host` for a local socket connection.

## Usage examples

### Recall versus ef_search

```bash
sysbench vector_search.lua $CONN $DATA --k=10 --recall-queries=500 \
    --ef-search-list=10,20,40,80,160,320,640 recall
```

Example output (64 dimensions, 20,000 rows):

```
EXPLAIN ANN query uses key   : vidx
EXPLAIN exact query uses key : nil

Computing exact top-10 for 100 queries (euclidean distance, 1 table(s))...
  exact search: avg 97.97 ms, p95 104.78 ms, 10.2 QPS (1 thread)

ef_search  recall@10  min        avg_ms     p95_ms     p99_ms     QPS
----------------------------------------------------------------------------
10         0.9660     0.70       0.113      0.155      0.181      8854.9
20         0.9830     0.80       0.125      0.157      0.183      7974.4
40         0.9950     0.80       0.177      0.244      0.275      5637.3
80         0.9990     0.90       0.298      0.497      0.542      3359.2
```

- `recall@k`: share of the true k nearest neighbours that the ANN query returned, averaged
  over all queries.
- `min`: recall of the worst single query. A value of 0 means the search missed every true
  neighbour, usually because it explored the wrong part of the graph.
- Each `ef_search` value gets one warm-up pass before it is timed, so the graph is in the
  MHNSW cache.
- The EXPLAIN check at the start fails if the exact query would use the index, and warns if
  the ANN query does not use it.

### Read-only throughput at a fixed ef_search

```bash
for t in 1 4 16 64; do
  sysbench vector_search.lua $CONN $DATA --threads=$t --time=60 --ef-search=40 run
done
```

Each sysbench event is one ANN search, so *transactions per sec.* is searches per second.

### Larger k

```bash
sysbench vector_search.lua $CONN $DATA --k=100 --ef-search-list=100,200,400 recall
sysbench vector_search.lua $CONN $DATA --k=100 --ef-search=200 --threads=16 --time=60 run
```

MariaDB searches with at least `k` candidates even when `mhnsw_ef_search` is lower.

### Throughput with sampled recall

```bash
sysbench vector_search.lua $CONN $DATA --threads=8 --time=60 --recall-sample=5 run
```

5% of the searches are repeated as exact searches. The recall summary is printed just before
sysbench's own statistics:

```
Vector search recall (sampled during run):
    sampled searches:                    163
    recall@10                            0.9933
SQL statistics:
    ...
```

> The exact searches are counted in the latency and throughput figures. Use a small sample, or
> use the `recall` command when you want clean performance numbers.

### Filtered search (WHERE + ORDER BY distance)

Each vector has a `grp` column (the cluster it was generated from). A filtered search adds
`WHERE grp = <cluster of the query vector>`:

```bash
# throughput: 1 unfiltered + 1 filtered search per event
sysbench vector_search.lua $CONN $DATA --searches=1 --filtered-searches=1 \
    --threads=8 --time=60 run

# recall of filtered queries
sysbench vector_search.lua $CONN $DATA --recall-filtered=on \
    --ef-search-list=10,40,160 recall
```

### Mixed read/write workload

```bash
# 4 searches, 1 insert, 1 update per event, each event in one transaction
sysbench vector_search.lua $CONN $DATA --searches=4 --inserts=1 --updates=1 \
    --threads=16 --time=60 run

# the same with each statement in autocommit mode
sysbench vector_search.lua $CONN $DATA --searches=4 --inserts=1 --updates=1 \
    --skip-trx=on --threads=16 --time=60 run
```

`--deletes=N` deletes a random row and inserts a new vector with the same id, so the table keeps
its size.

Concurrent writes to a vector index often fail with error **1020** (*Record has changed since
last read*). sysbench retries these events by default and counts them as *ignored errors*.
Autocommit mode (`--skip-trx=on`) makes them much rarer. To stop at the first error instead,
add `--mysql-ignore-errors=none`.

Writes change the data, so recall measured after a write workload is not comparable with
recall measured before it. Run `cleanup` and `prepare` again before comparing.

### Comparing index parameters (M, build mode)

```bash
for m in 8 16 32 48; do
  sysbench vector_search.lua $CONN $DATA cleanup
  sysbench vector_search.lua $CONN $DATA --m=$m --threads=4 prepare
  sysbench vector_search.lua $CONN $DATA --ef-search-list=20,40,80 recall
done
```

Build the index after the data is loaded (prepare prints the load time and the index build
time separately):

```bash
sysbench vector_search.lua $CONN $DATA --index-after-load=on --threads=4 prepare
```

### Cosine distance

```bash
sysbench vector_search.lua $CONN $DATA --distance=cosine --threads=4 prepare
sysbench vector_search.lua $CONN $DATA --distance=cosine recall
sysbench vector_search.lua $CONN $DATA --distance=cosine --threads=16 --time=60 run
```

Use the same `--distance` for every command. If it differs from the index's `DISTANCE`,
MariaDB cannot use the index and the `recall` command warns about it.

### Brute-force baseline (no index)

```bash
sysbench vector_search.lua $CONN $DATA --no-index=on --threads=4 prepare
sysbench vector_search.lua $CONN $DATA --no-index=on --threads=16 --time=60 run
```

### Other storage engines

```bash
sysbench vector_search.lua $CONN $DATA --engine=Aria --threads=4 prepare
```

The vector index supports InnoDB, MyISAM and Aria.

### Typical embedding sizes

```bash
# OpenAI text-embedding-3-small / many sentence transformers
DATA="--tables=1 --table-size=1000000 --dimensions=1536"
# BERT-base family
DATA="--tables=1 --table-size=1000000 --dimensions=768"
```

At 768 dimensions or more, a large `mhnsw_max_cache_size` on the server matters a lot (see
below).

## Options

### Data set

| Option | Default | Description |
|--------|---------|-------------|
| `--tables` | 1 | Number of tables. Searches pick a table at random. |
| `--table-size` | 10000 | Vectors per table. |
| `--dimensions` | 128 | Vector dimensions. |
| `--clusters` | 100 | Number of gaussian clusters the vectors are drawn from (0 = uniform in [-1,1]). |
| `--cluster-spread` | 0.8 | Standard deviation of the points around their cluster centre. |
| `--seed` | 42 | Seed for the cluster centres and the `recall` query set. |
| `--engine` | InnoDB | Storage engine. |

### Index

| Option | Default | Description |
|--------|---------|-------------|
| `--distance` | euclidean | `euclidean` or `cosine`. |
| `--m` | 16 | MHNSW `M` (graph degree, 3–200). Higher means better recall, a bigger index and slower writes. |
| `--index-after-load` | off | Load the data first, then run `ALTER TABLE ... ADD VECTOR INDEX`. |
| `--no-index` | off | Create no vector index (brute-force baseline). |

### Workload (`run`)

| Option | Default | Description |
|--------|---------|-------------|
| `--k` | 10 | `LIMIT k`: neighbours returned per search. |
| `--ef-search` | 0 | Sets `mhnsw_ef_search` for each session (0 = server default). |
| `--searches` | 1 | ANN searches per event. |
| `--filtered-searches` | 0 | ANN searches with `WHERE grp=?` per event. |
| `--inserts` | 0 | INSERTs per event. |
| `--updates` | 0 | UPDATEs of a random vector per event. |
| `--deletes` | 0 | DELETE plus re-INSERT per event. |
| `--skip-trx` | off | Do not wrap events that write in `BEGIN`/`COMMIT`. |
| `--recall-sample` | 0 | Percentage (0–100) of searches that are also run as exact searches to measure recall. |

### Recall (`recall`)

| Option | Default | Description |
|--------|---------|-------------|
| `--recall-queries` | 100 | Number of query vectors. They are spread across the tables. |
| `--ef-search-list` | 10,20,40,80,160,320 | `mhnsw_ef_search` values to evaluate. |
| `--recall-filtered` | off | Evaluate filtered (`WHERE grp=?`) searches instead. |

All standard sysbench options (`--threads`, `--time`, `--events`, `--report-interval`,
`--percentile`, `--histogram`, `--mysql-*`) also apply.

## Data generation

Uniformly random high-dimensional vectors are a poor test for ANN indexes because every point
is roughly the same distance from every other. The script instead draws each vector from one of
`--clusters` gaussian clusters, which is closer to real embeddings:

- Cluster centres are uniform in [-1,1] and come from a fixed generator seeded by `--seed`.
  They are identical in every thread and every command.
- Each point is its cluster centre plus gaussian noise with standard deviation
  `--cluster-spread`.
- Query vectors come from the same distribution but are new points, not rows in the table.
- The `recall` query set is fixed for a given `--seed`, so its results can be repeated and
  compared.

`--cluster-spread` sets how hard the data is. Because centre spacing and cluster radius both
grow with the square root of the dimensions, the effect of a given spread does not depend on
`--dimensions`:

| spread | effect |
|--------|--------|
| ≤ 0.4  | Clusters are well separated. Recall is near 1.0, but a few queries can score 0 when the search lands in the wrong cluster. |
| 0.8 (default) | Clusters overlap, which gives a useful recall/ef_search curve. |
| ≥ 1.5  | Close to uniform noise: the hardest case. |

The data options (`--dimensions`, `--clusters`, `--cluster-spread`, `--seed`) must be the
same for `prepare`, `run` and `recall`.

## Server settings worth tuning

| Variable | Notes |
|----------|-------|
| `mhnsw_max_cache_size` | Memory for the cached MHNSW graph. If it is smaller than the graph, search performance drops sharply. Raise it for large tables and high dimensions. |
| `mhnsw_ef_search` | Default ef_search (overridden by `--ef-search`). |
| `mhnsw_default_m`, `mhnsw_default_distance` | Defaults used when an index does not specify them. The script always specifies both. |
| `innodb_buffer_pool_size` | Should hold the table and the index for in-memory results. |

## Interpreting the results

- **Searches per second**: in `run` with the default `--searches=1`, this is *transactions per
  sec.*. With several statements per event, look at the *read* queries per second.
- **Latency**: sysbench reports it per event. Use `--percentile=99` or `--histogram` for tail
  latency.
- **Recall**: compare `recall` results only between data sets prepared with the same options,
  and before any write workload changes the data.
- A good report pairs each throughput number with the recall at the same `--ef-search` and `--k`.

## Notes and limitations

- With `--recall-sample`, the script keeps per-thread counters in a temporary table,
  `sbvec_recall_stats`, and drops it at the end of the run. `cleanup` also drops it.
- The `recall` command runs on one connection, so its QPS figures are single-threaded. Use
  `run` for throughput under concurrency.
- Exact searches scan the whole table, so `recall` on large tables takes time. For example,
  100 queries on 1M rows at 768 dimensions can take minutes. Reduce `--recall-queries` if
  needed.
- Updates and deletes pick ids in `1..table-size`. Rows added by `--inserts`
  can still be returned by searches but are never updated or deleted.

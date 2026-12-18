#!/usr/bin/env sysbench
-- ---------------------------------------------------------------------------
-- vector_search.lua - sysbench benchmark for MariaDB vector search (MHNSW)
--
-- Measures throughput/latency of approximate nearest-neighbour (ANN) queries
-- that use a MariaDB VECTOR INDEX, and their recall against an exact
-- (brute-force) search.
--
-- Requires MariaDB 11.7+ (VECTOR type, VECTOR INDEX, VEC_DISTANCE_*).
--
-- Commands:
--   prepare  create tables, load clustered random vectors, build the index
--   run      timed workload: ANN searches (+ optional writes / recall check)
--   recall   recall@k and latency for each value in --ef-search-list
--   cleanup  drop the tables
--
-- Examples:
--   sysbench vector_search.lua --mysql-user=sb --mysql-password=sb \
--       --mysql-db=sbtest --tables=4 --table-size=100000 --dimensions=128 \
--       --threads=4 prepare
--
--   sysbench vector_search.lua --mysql-user=sb --mysql-password=sb \
--       --mysql-db=sbtest --tables=4 --table-size=100000 --dimensions=128 \
--       --threads=16 --time=60 --report-interval=10 --ef-search=40 run
--
--   sysbench vector_search.lua --mysql-user=sb --mysql-password=sb \
--       --mysql-db=sbtest --tables=4 --table-size=100000 --dimensions=128 \
--       --recall-queries=200 --ef-search-list=10,20,40,80,160,320 recall
--
-- The data and query generators are deterministic for a given --seed, so
-- prepare/run/recall must be invoked with the same --dimensions, --clusters,
-- --cluster-spread and --seed.
-- ---------------------------------------------------------------------------

local ffi = require("ffi")

sysbench.cmdline.options = {
   -- data set ---------------------------------------------------------------
   tables          = {"Number of tables", 1},
   table_size      = {"Number of vectors per table", 10000},
   dimensions      = {"Vector dimensions", 128},
   clusters        = {"Number of gaussian clusters the vectors are drawn " ..
                      "from (0 = uniform random in [-1,1])", 100},
   cluster_spread  = {"Std-dev of the points around their cluster centre",
                      0.8},
   seed            = {"Seed for cluster centres (must match between " ..
                      "prepare/run/recall)", 42},
   engine          = {"Storage engine (InnoDB, MyISAM, Aria)", "InnoDB"},
   -- index --------------------------------------------------------------------
   distance        = {"Distance: euclidean or cosine", "euclidean"},
   m               = {"MHNSW M parameter (graph degree), 3..200", 16},
   index_after_load = {"Create the vector index after loading the data " ..
                       "instead of maintaining it during inserts", false},
   no_index        = {"Do not create a vector index at all (baseline " ..
                      "brute-force benchmark)", false},
   -- workload -----------------------------------------------------------------
   k               = {"Number of neighbours to return (LIMIT k)", 10},
   ef_search       = {"Session mhnsw_ef_search (0 = server default)", 0},
   searches        = {"ANN searches per event", 1},
   filtered_searches = {"ANN searches with a WHERE grp=? filter per event",
                        0},
   inserts         = {"Vector INSERTs per event", 0},
   updates         = {"Vector UPDATEs per event", 0},
   deletes         = {"DELETE + re-INSERT per event", 0},
   skip_trx        = {"Do not wrap events with writes in BEGIN/COMMIT",
                      false},
   recall_sample   = {"run: percentage (0-100) of ANN searches also " ..
                      "executed as exact search to measure recall " ..
                      "(the exact search time is counted in latency!)", 0},
   -- recall command -----------------------------------------------------------
   recall_queries  = {"recall: number of query vectors", 100},
   ef_search_list  = {"recall: comma separated mhnsw_ef_search values " ..
                      "to evaluate", "10,20,40,80,160,320"},
   recall_filtered = {"recall: also evaluate filtered (WHERE grp=?) " ..
                      "searches", false},
}

sysbench.cmdline.commands = {
   prepare = {function () cmd_prepare() end, sysbench.cmdline.PARALLEL_COMMAND},
   recall  = {function () cmd_recall() end},
}

-- ---------------------------------------------------------------------------
-- helpers
-- ---------------------------------------------------------------------------

pcall(ffi.cdef, [[
   struct sbv_timespec { long tv_sec; long tv_nsec; };
   int clock_gettime(int clk_id, struct sbv_timespec *tp);
]])
local ts = ffi.new("struct sbv_timespec")
local function now()
   ffi.C.clock_gettime(1, ts)            -- CLOCK_MONOTONIC
   return tonumber(ts.tv_sec) + tonumber(ts.tv_nsec) * 1e-9
end

local function check_options()
   local o = sysbench.opt
   if o.distance ~= "euclidean" and o.distance ~= "cosine" then
      error("--distance must be 'euclidean' or 'cosine'")
   end
   if o.dimensions < 1 then error("--dimensions must be >= 1") end
   if o.k < 1 then error("--k must be >= 1") end
   if o.m < 3 or o.m > 200 then error("--m must be between 3 and 200") end
end

local DIST_FUNC = {
   euclidean = "VEC_DISTANCE_EUCLIDEAN",
   cosine    = "VEC_DISTANCE_COSINE",
}

local function dist_func()
   return DIST_FUNC[sysbench.opt.distance]
end

-- Deterministic Park-Miller PRNG (exact in doubles), used so that every
-- thread / command sees the same cluster centres and recall query set.
local Lcg = {}
Lcg.__index = Lcg
function Lcg.new(seed)
   local s = seed % 2147483647
   if s <= 0 then s = s + 2147483646 end
   return setmetatable({s = s}, Lcg)
end
function Lcg:next()                       -- uniform (0,1)
   self.s = (self.s * 16807) % 2147483647
   return self.s / 2147483647
end

local function gauss(u1, u2)
   return math.sqrt(-2 * math.log(u1)) * math.cos(2 * math.pi * u2)
end

-- cluster centres -----------------------------------------------------------
local centres

local function init_centres()
   if centres then return end
   centres = {}
   local nc = sysbench.opt.clusters
   local d = sysbench.opt.dimensions
   local r = Lcg.new(sysbench.opt.seed)
   for c = 1, nc do
      local v = {}
      for i = 1, d do v[i] = r:next() * 2 - 1 end
      centres[c] = v
   end
end

-- Builds a vector text '[x1,x2,...]'. 'rnd' returns uniform doubles in (0,1).
-- Returns the vector literal and its cluster number (0 if uniform).
local buf = {}
local function gen_vector(rnd)
   local o = sysbench.opt
   local d = o.dimensions
   local nc = o.clusters
   if nc <= 0 then
      for i = 1, d do buf[i] = string.format("%.6f", rnd() * 2 - 1) end
      return "[" .. table.concat(buf, ",", 1, d) .. "]", 0
   end
   local c = math.floor(rnd() * nc) + 1
   if c > nc then c = nc end
   local cv = centres[c]
   local s = o.cluster_spread
   for i = 1, d do
      buf[i] = string.format("%.6f", cv[i] + s * gauss(rnd(), rnd()))
   end
   return "[" .. table.concat(buf, ",", 1, d) .. "]", c
end

-- uniform (0,1) from sysbench's per-thread RNG
local function sb_rnd()
   local x = sysbench.rand.uniform_double()
   if x <= 0 then x = 1e-12 end
   return x
end

local function index_clause()
   return string.format("VECTOR INDEX vidx (v) M=%d DISTANCE=%s",
                        sysbench.opt.m, sysbench.opt.distance)
end

-- ---------------------------------------------------------------------------
-- prepare
-- ---------------------------------------------------------------------------

local function create_table(con, n)
   local o = sysbench.opt
   local idx = ""
   if not o.no_index and not o.index_after_load then
      idx = ",\n  " .. index_clause()
   end

   print(string.format("Creating table 'sbvec%d'...", n))
   con:query(string.format([[
CREATE TABLE sbvec%d (
  id  INT UNSIGNED NOT NULL AUTO_INCREMENT,
  grp INT UNSIGNED NOT NULL DEFAULT 0,
  v   VECTOR(%d) NOT NULL,
  PRIMARY KEY (id),
  KEY k_grp (grp)%s
) ENGINE=%s]], n, o.dimensions, idx, o.engine))

   print(string.format("Inserting %d vectors (dim=%d) into 'sbvec%d'...",
                       o.table_size, o.dimensions, n))
   local t0 = now()
   local batch = math.max(1, math.floor(200000 / (o.dimensions * 10)))
   local rows = {}
   local inserted = 0
   local trx = o.engine:lower() == "innodb"
   if trx then con:query("BEGIN") end
   for i = 1, o.table_size do
      local v, c = gen_vector(sb_rnd)
      rows[#rows + 1] = string.format("(%d,%d,VEC_FromText('%s'))", i, c, v)
      if #rows >= batch or i == o.table_size then
         con:query("INSERT INTO sbvec" .. n .. " (id,grp,v) VALUES " ..
                   table.concat(rows, ","))
         inserted = inserted + #rows
         rows = {}
         if trx and inserted % 10000 < batch then
            con:query("COMMIT")
            con:query("BEGIN")
         end
      end
   end
   if trx then con:query("COMMIT") end
   local t1 = now()
   print(string.format("  'sbvec%d': %d rows loaded in %.1fs (%.0f rows/s)",
                       n, o.table_size, t1 - t0, o.table_size / (t1 - t0)))

   if not o.no_index and o.index_after_load then
      print(string.format("Creating vector index on 'sbvec%d'...", n))
      con:query(string.format("ALTER TABLE sbvec%d ADD %s", n,
                              index_clause()))
      print(string.format("  'sbvec%d': index built in %.1fs", n,
                          now() - t1))
   end
end

function cmd_prepare()
   check_options()
   init_centres()
   local drv = sysbench.sql.driver()
   local con = drv:connect()
   for i = sysbench.tid % sysbench.opt.threads + 1, sysbench.opt.tables,
      sysbench.opt.threads do
      create_table(con, i)
   end
   con:disconnect()
end

-- ---------------------------------------------------------------------------
-- cleanup
-- ---------------------------------------------------------------------------

function cleanup()
   local drv = sysbench.sql.driver()
   local con = drv:connect()
   for i = 1, sysbench.opt.tables do
      print(string.format("Dropping table 'sbvec%d'...", i))
      con:query("DROP TABLE IF EXISTS sbvec" .. i)
   end
   con:query("DROP TABLE IF EXISTS sbvec_recall_stats")
end

-- ---------------------------------------------------------------------------
-- search helpers (shared by run and recall)
-- ---------------------------------------------------------------------------

local function ann_sql(tbl, vec, grp)
   local where = grp and string.format(" WHERE grp=%d", grp) or ""
   return string.format(
      "SELECT id FROM sbvec%d%s ORDER BY %s(v, VEC_FromText('%s')) LIMIT %d",
      tbl, where, dist_func(), vec, sysbench.opt.k)
end

-- Exact search: the vector index is explicitly ignored -> full scan.
local function exact_sql(tbl, vec, grp)
   local where = grp and string.format(" WHERE grp=%d", grp) or ""
   local ign = sysbench.opt.no_index and "" or " IGNORE INDEX (vidx)"
   return string.format(
      "SELECT id FROM sbvec%d%s%s ORDER BY %s(v, VEC_FromText('%s')) LIMIT %d",
      tbl, ign, where, dist_func(), vec, sysbench.opt.k)
end

local function fetch_ids(con, sql)
   local rs = con:query(sql)
   local ids, n = {}, 0
   for _ = 1, rs.nrows do
      local row = rs:fetch_row()
      ids[row[1]] = true
      n = n + 1
   end
   rs:free()
   return ids, n
end

local function overlap(a, b)
   local hit = 0
   for id in pairs(a) do
      if b[id] then hit = hit + 1 end
   end
   return hit
end

local function set_ef(con, ef)
   if ef and ef > 0 then
      con:query("SET SESSION mhnsw_ef_search = " .. ef)
   end
end

-- ---------------------------------------------------------------------------
-- run
-- ---------------------------------------------------------------------------

local recall_hits, recall_total, recall_queries = 0, 0, 0

function thread_init()
   check_options()
   init_centres()
   drv = sysbench.sql.driver()
   con = drv:connect()
   set_ef(con, sysbench.opt.ef_search)
   if sysbench.opt.recall_sample > 0 and sysbench.tid == 0 then
      con:query("DROP TABLE IF EXISTS sbvec_recall_stats")
      con:query([[CREATE TABLE sbvec_recall_stats (
                    thread INT NOT NULL PRIMARY KEY,
                    queries BIGINT NOT NULL, hits BIGINT NOT NULL,
                    total BIGINT NOT NULL) ENGINE=InnoDB]])
   end
end

local function print_run_recall(c)
   local rs = c:query("SELECT SUM(queries), SUM(hits), SUM(total) " ..
                      "FROM sbvec_recall_stats")
   local row = rs:fetch_row()
   local q, h, t = tonumber(row[1]) or 0, tonumber(row[2]) or 0,
                   tonumber(row[3]) or 0
   print("")
   print("Vector search recall (sampled during run):")
   print(string.format("    sampled searches:                    %d", q))
   print(string.format("    recall@%-4d                          %.4f",
                       sysbench.opt.k, t > 0 and h / t or 0))
end

-- Recall measured during 'run': every thread stores its counters, the last
-- one to finish (serialized by GET_LOCK) prints the aggregate, which then
-- appears just before sysbench's own summary.
function thread_done()
   if sysbench.opt.recall_sample > 0 then
      con:query("SELECT GET_LOCK('sbvec_recall', 60)")
      con:query(string.format(
         "REPLACE INTO sbvec_recall_stats VALUES (%d,%d,%d,%d)",
         sysbench.tid, recall_queries, recall_hits, recall_total))
      local rs = con:query("SELECT COUNT(*) FROM sbvec_recall_stats")
      if tonumber(rs:fetch_row()[1]) == sysbench.opt.threads then
         print_run_recall(con)
         con:query("DROP TABLE sbvec_recall_stats")
      end
      con:query("SELECT RELEASE_LOCK('sbvec_recall')")
   end
   con:disconnect()
end

local function rand_table()
   return sysbench.rand.uniform(1, sysbench.opt.tables)
end

local function do_search(filtered)
   local tbl = rand_table()
   local vec, c = gen_vector(sb_rnd)
   local grp = nil
   if filtered then
      grp = (sysbench.opt.clusters > 0) and c or 0
   end
   local ann = fetch_ids(con, ann_sql(tbl, vec, grp))
   if sysbench.opt.recall_sample > 0 and
      sysbench.rand.uniform_double() * 100 < sysbench.opt.recall_sample then
      local exact, n = fetch_ids(con, exact_sql(tbl, vec, grp))
      recall_hits = recall_hits + overlap(ann, exact)
      recall_total = recall_total + n
      recall_queries = recall_queries + 1
   end
end

local function do_insert(tbl)
   local vec, c = gen_vector(sb_rnd)
   con:query(string.format(
      "INSERT INTO sbvec%d (grp, v) VALUES (%d, VEC_FromText('%s'))",
      tbl, c, vec))
end

function event()
   local o = sysbench.opt
   local writes = o.inserts + o.updates + o.deletes > 0
   local trx = writes and not o.skip_trx

   if trx then con:query("BEGIN") end

   for _ = 1, o.searches do do_search(false) end
   for _ = 1, o.filtered_searches do do_search(true) end

   for _ = 1, o.inserts do do_insert(rand_table()) end

   for _ = 1, o.updates do
      local vec, c = gen_vector(sb_rnd)
      con:query(string.format(
         "UPDATE sbvec%d SET grp=%d, v=VEC_FromText('%s') WHERE id=%d",
         rand_table(), c, vec, sysbench.rand.default(1, o.table_size)))
   end

   for _ = 1, o.deletes do
      local tbl = rand_table()
      local id = sysbench.rand.default(1, o.table_size)
      con:query(string.format("DELETE FROM sbvec%d WHERE id=%d", tbl, id))
      local vec, c = gen_vector(sb_rnd)
      con:query(string.format(
         "INSERT INTO sbvec%d (id, grp, v) VALUES (%d, %d, VEC_FromText('%s'))",
         tbl, id, c, vec))
   end

   if trx then con:query("COMMIT") end
end

-- ---------------------------------------------------------------------------
-- recall command
-- ---------------------------------------------------------------------------

local function percentile(sorted, p)
   if #sorted == 0 then return 0 end
   local i = math.max(1, math.ceil(#sorted * p / 100))
   return sorted[i]
end

function cmd_recall()
   check_options()
   init_centres()
   local o = sysbench.opt
   local con = sysbench.sql.driver():connect()

   local efs = {}
   for s in string.gmatch(o.ef_search_list, "[^,%s]+") do
      efs[#efs + 1] = tonumber(s)
   end

   -- Sanity checks: the ANN query must use the index, the exact one must not.
   local probe_vec = gen_vector(function () return 0.5 end)
   local function explain_key(sql)
      local rs = con:query("EXPLAIN " .. sql)
      local row = rs:fetch_row()
      -- EXPLAIN columns: id select_type table type possible_keys key ...
      return row[6]
   end
   local ann_key = explain_key(ann_sql(1, probe_vec))
   local exact_key = explain_key(exact_sql(1, probe_vec))
   print(string.format("EXPLAIN ANN query uses key   : %s", tostring(ann_key)))
   print(string.format("EXPLAIN exact query uses key : %s",
                       tostring(exact_key)))
   if not o.no_index and ann_key ~= "vidx" then
      print("WARNING: the ANN query does not use the vector index, check " ..
            "--distance matches the index DISTANCE")
   end
   if exact_key == "vidx" then
      error("exact query still uses the vector index, recall would be " ..
            "meaningless")
   end

   -- Deterministic query set (independent of sysbench's RNG).
   local qr = Lcg.new(o.seed * 7919 + 1)
   local function qrnd() return qr:next() end
   local queries = {}
   for i = 1, o.recall_queries do
      local vec, c = gen_vector(qrnd)
      queries[i] = {
         tbl = (i - 1) % o.tables + 1,
         vec = vec,
         grp = o.recall_filtered and c or nil,
      }
   end

   print(string.format(
      "\nComputing exact top-%d for %d queries (%s distance, %d table(s))...",
      o.k, #queries, o.distance, o.tables))
   local t0 = now()
   local exact_lat = {}
   for i, q in ipairs(queries) do
      local s = now()
      q.exact, q.n = fetch_ids(con, exact_sql(q.tbl, q.vec, q.grp))
      exact_lat[i] = (now() - s) * 1000
   end
   local exact_time = now() - t0
   table.sort(exact_lat)
   print(string.format(
      "  exact search: avg %.2f ms, p95 %.2f ms, %.1f QPS (1 thread)\n",
      exact_time * 1000 / #queries, percentile(exact_lat, 95),
      #queries / exact_time))

   print(string.format("%-10s %-10s %-10s %-10s %-10s %-10s %-10s",
                       "ef_search", "recall@" .. o.k, "min", "avg_ms",
                       "p95_ms", "p99_ms", "QPS"))
   print(string.rep("-", 76))

   for _, ef in ipairs(efs) do
      set_ef(con, ef)
      -- one warm-up pass so that the graph is in the MHNSW cache
      for _, q in ipairs(queries) do
         fetch_ids(con, ann_sql(q.tbl, q.vec, q.grp))
      end
      local hits, total, minr = 0, 0, 1
      local lat = {}
      local t = now()
      for i, q in ipairs(queries) do
         local s = now()
         local ann = fetch_ids(con, ann_sql(q.tbl, q.vec, q.grp))
         lat[i] = (now() - s) * 1000
         local h = overlap(ann, q.exact)
         hits = hits + h
         total = total + q.n
         if q.n > 0 then minr = math.min(minr, h / q.n) end
      end
      local el = now() - t
      table.sort(lat)
      print(string.format("%-10d %-10.4f %-10.2f %-10.3f %-10.3f %-10.3f %-10.1f",
                          ef, total > 0 and hits / total or 0, minr,
                          el * 1000 / #queries, percentile(lat, 95),
                          percentile(lat, 99), #queries / el))
   end
   con:disconnect()
end

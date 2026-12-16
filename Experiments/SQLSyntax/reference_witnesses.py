#!/usr/bin/env python3
"""Independent handwritten SQL semantics witnesses; does not compile/test a Swift DSL.
Run via Python's sqlite3 on a disposable in-memory database.
Records capability HOLD for optional features, never changes engine or loads extensions.
"""
import json
import sqlite3

db = sqlite3.connect(":memory:")
db.execute("PRAGMA foreign_keys=ON")
db.executescript("""
CREATE TABLE docs(id INTEGER PRIMARY KEY, category TEXT, status TEXT, sz INTEGER, meta TEXT);
INSERT INTO docs VALUES
(1,'a','active',10,'{"tags":["x","y"],"v":null}'),
(2,'a','active',20,'{"tags":["x"],"v":2}'),
(3,'b',NULL,5,'{"tags":[],"v":true}'),
(4,'b','active',7,'{"tags":["z"]}');
CREATE TABLE notes(doc_id INTEGER, body TEXT);
INSERT INTO notes VALUES(1,'keep'),(1,'other'),(3,'other');
CREATE TABLE "a.b"("a""b" TEXT);
INSERT INTO "a.b" VALUES('quoted');
""")
results = []

def witness(id, sql, args, expected):
    got = db.execute(sql, args).fetchall()
    if got != expected:
        raise AssertionError(f"{id}: {got!r} != {expected!r}")
    results.append({"id": id, "status": "PASS"})

def capability(id, probe_sql, probe_args, checks):
    try:
        db.execute(probe_sql, probe_args).fetchall()
    except sqlite3.OperationalError as error:
        results.append({"id": id, "status": "HOLD", "reason": str(error)})
        return
    checks()

witness("E01_quoted_parts", 'SELECT "a""b" FROM "a.b"', (), [("quoted",)])
witness("E06_bound_value", "SELECT id FROM docs WHERE status = ? ORDER BY id", ("active",), [(1,), (2,), (4,)])
witness("E06_hostile_text", "SELECT id FROM docs WHERE status = ?", ("' OR 1=1 --",), [])
witness("E07_E09_null_operators", "SELECT NULL = NULL, NULL IS NULL, NULL IS NOT NULL", (), [(None, 1, 0)])
witness("E08_is_distinct", "SELECT NULL IS DISTINCT FROM NULL, NULL IS NOT DISTINCT FROM NULL", (), [(0, 1)])
witness("E10_three_valued_logic", "SELECT NULL AND 0, NULL AND 1, NULL OR 1, NULL OR 0, NOT NULL", (), [(0, None, 1, None, None)])
witness("E11_precedence", "SELECT 2+3*4, (2+3)*4, 7/2, 7/2.0", (), [(14,20,3,3.5)])
witness("E16_empty_list", "SELECT NULL IN (), NULL NOT IN (), 1 NOT IN ()", (), [(0,1,1)])
witness("E16_null_list", "SELECT 1 IN (1,NULL), 3 IN (1,NULL), 3 NOT IN (1,NULL)", (), [(1,None,None)])
witness("E18_like_escape", "SELECT 'a_b' LIKE ? ESCAPE ?", ("a!_b","!"), [(1,)])
witness("E22_case", "SELECT CASE status WHEN 'active' THEN 1 ELSE 0 END FROM docs ORDER BY id", (), [(1,),(1,),(0,),(1,)])
witness("Q01_Q13_Q14_group_having", "SELECT category, count(*), sum(sz) FROM docs WHERE status=? GROUP BY category HAVING count(*)>? ORDER BY category", ("active",1), [("a",2,30)])
witness("Q07_left_join_on", "SELECT d.id,n.body FROM docs d LEFT JOIN notes n ON n.doc_id=d.id AND n.body=? ORDER BY d.id", ("keep",), [(1,"keep"),(2,None),(3,None),(4,None)])
witness("Q07_left_join_where", "SELECT d.id,n.body FROM docs d LEFT JOIN notes n ON n.doc_id=d.id WHERE n.body=? ORDER BY d.id", ("keep",), [(1,"keep")])
witness("Q16_null_order", "SELECT id FROM docs ORDER BY status ASC NULLS FIRST, id DESC", (), [(3,),(4,),(2,),(1,)])
witness("Q19_union_all", "SELECT id FROM (SELECT id FROM docs WHERE id<=2 UNION ALL SELECT id FROM docs WHERE id=2) ORDER BY id", (), [(1,),(2,),(2,)])
witness("Q21_recursive", "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<3) SELECT i FROM n ORDER BY i", (), [(1,),(2,),(3,)])
witness("Q25_window_frame", "SELECT id,sum(sz) OVER (PARTITION BY category ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM docs ORDER BY id", (), [(1,10),(2,30),(3,5),(4,12)])
witness("W05_upsert_returning", "INSERT INTO docs(id,category,status,sz,meta) VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET sz=excluded.sz RETURNING id,sz", (1,"a","active",11,"{}"), [(1,11)])
witness("W11_write_effect", "SELECT sz FROM docs WHERE id=1", (), [(11,)])
witness("J02_null_vs_missing", "SELECT id,json_type(meta,'$.v'),typeof(json_extract(meta,'$.v')) FROM docs ORDER BY id", (), [(1,"null","null"),(2,"integer","integer"),(3,"true","integer"),(4,None,"null")])
witness("J08_json_each", "SELECT docs.id,j.value FROM docs,json_each(docs.meta,'$.tags') j ORDER BY docs.id,j.key", (), [(1,"x"),(1,"y"),(2,"x"),(4,"z")])
witness("J03_json_value_origin", "SELECT json_object('a', ?), json_object('a',json(?))", ("[1]","[1]"), [('{"a":"[1]"}','{"a":[1]}')])
witness("J02_json_arrow", """SELECT typeof('{"v":7}' -> '$.v'), typeof('{"v":7}' ->> '$.v')""", (), [("text","integer")])
capability("jsonb", "SELECT jsonb(?)", ('{"x":1}',), lambda: witness("J01_jsonb_blob", "SELECT typeof(jsonb(?)), json_extract(jsonb(?),'$.x')", ('{"x":1}','{"x":1}'), [("blob",1)]))
capability("jsonb_each", "SELECT * FROM jsonb_each(jsonb(?))", ('[{}]',), lambda: witness("J08_jsonb_each", "SELECT typeof(value) FROM jsonb_each(jsonb(?))", ('[{}]',), [("blob",)]))
db.execute("CREATE INDEX docs_v ON docs(json_extract(meta,'$.v'))")
# Verify semantic equality; do not make exact EXPLAIN output a portable gate.
witness("J10_literal_index_path", "SELECT id FROM docs WHERE json_extract(meta,'$.v') = ? ORDER BY id", (2,), [(2,)])
witness("J10_bound_path", "SELECT id FROM docs WHERE json_extract(meta,?) = ? ORDER BY id", ("$.v",2), [(2,)])

try:
    db.execute("CREATE VIRTUAL TABLE docs_fts USING fts5(body)")
except sqlite3.OperationalError as error:
    results.append({"id":"fts5","status":"HOLD","reason":str(error)})
else:
    db.executemany("INSERT INTO docs_fts(rowid,body) VALUES(?,?)",[(1,"apple red"),(2,"apple tree"),(3,"blue sky")])
    witness("T02_fts_match", "SELECT rowid FROM docs_fts WHERE docs_fts MATCH ? ORDER BY rowid", ("apple",), [(1,),(2,)])
    witness("T04_fts_highlight", "SELECT highlight(docs_fts,0,'[',']') FROM docs_fts WHERE docs_fts MATCH ? ORDER BY rowid", ("apple",), [("[apple] red",),("[apple] tree",)])

results.append({"id":"vector_providers","status":"HOLD","reason":"not installed; must use separate pinned vector experiment"})
results.append({"id":"swift_renderer","status":"HOLD","reason":"no native Swift compilation in this witness"})
report = {"sqlite_version":sqlite3.sqlite_version,"source_id":db.execute("SELECT sqlite_source_id()").fetchone()[0],"compile_options":[r[0] for r in db.execute("PRAGMA compile_options")],"pass":sum(x["status"]=="PASS" for x in results),"hold":sum(x["status"]=="HOLD" for x in results),"results":results}
print(json.dumps(report,indent=2))
db.close()

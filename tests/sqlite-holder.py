#!/usr/bin/env python3
"""tests/sqlite-holder.py — 扮演开着 WAL 库的线上服务（backup.bats 用）。

用法: sqlite-holder.py <库> lock|nolock <控制文件前缀>
建库并切到 WAL，库文件里写一行 base，WAL 里再写一行 in-wal（关掉自动检查点，让它留在 WAL 里）。
nolock：在进程里另外 open/close 一次库文件和 -shm——POSIX 规定这会让进程丢掉对该文件的全部锁，
生产上 Komari 就是这个状态（两个文件上都没有锁）。写好 <前缀>.ready 后等 <前缀>.go，再写一行 after，
把「完整性 行数」写进 <前缀>.done 后退出。
"""
import os
import sqlite3
import sys
import time

db, mode, ctl = sys.argv[1:4]
c = sqlite3.connect(db, isolation_level=None)
c.execute("PRAGMA journal_mode=WAL")
c.execute("PRAGMA wal_autocheckpoint=0")
c.execute("CREATE TABLE IF NOT EXISTS t(x)")
c.execute("INSERT INTO t VALUES ('base')")
c.execute("PRAGMA wal_checkpoint(TRUNCATE)")
c.execute("INSERT INTO t VALUES ('in-wal')")
if mode == "nolock":
    for f in (db, db + "-shm"):
        os.close(os.open(f, os.O_RDONLY))
open(ctl + ".ready", "w").close()
for _ in range(600):
    if os.path.exists(ctl + ".go"):
        break
    time.sleep(0.05)
c.execute("INSERT INTO t VALUES ('after')")
r = c.execute("PRAGMA integrity_check").fetchone()[0]
n = c.execute("SELECT count(*) FROM t").fetchone()[0]
with open(ctl + ".done", "w") as f:
    f.write(f"{r} {n}\n")

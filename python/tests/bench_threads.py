"""Measures whether renders on several threads run in parallel, which they do
only if wasmtime's calls release the GIL. Not collected by pytest.

    PYTHONPATH=<installed wheel> python python/tests/bench_threads.py [--renders N] [--threads 1,2,4,8]

Prints renders per second for each thread count and the speedup over one
thread, rendering corpus/skeleton.
"""

from __future__ import annotations

import argparse
import threading
import time

from helpers import SKELETON

import roc_pdf as pdf


def rate(threads: int, renders: int) -> float:
    start = threading.Barrier(threads + 1)

    def work() -> None:
        pdf.render_json(SKELETON)  # creates this thread's instance
        start.wait()
        for _ in range(renders):
            pdf.render_json(SKELETON)

    workers = [threading.Thread(target=work) for _ in range(threads)]
    for worker in workers:
        worker.start()
    start.wait()
    began = time.perf_counter()
    for worker in workers:
        worker.join()
    return threads * renders / (time.perf_counter() - began)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--renders", type=int, default=200)
    parser.add_argument("--threads", default="1,2,4,8")
    args = parser.parse_args()
    pdf.init()
    single = rate(1, args.renders)
    for threads in map(int, args.threads.split(",")):
        measured = single if threads == 1 else rate(threads, args.renders)
        print(f"{threads} threads: {measured:.0f} renders/s, {measured / single:.2f}x one thread")


if __name__ == "__main__":
    main()

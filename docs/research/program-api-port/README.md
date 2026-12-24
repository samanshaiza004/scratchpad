# Program API port: trial tasks and tests

Evidence for [Porting Scratchpad to the program API](https://github.com/Carnival-Science/Alicorn/blob/master/docs/research/scratchpad-program-api-port.md),
which holds the results.

- `common.md` holds the rules every agent received. `t1.md` to `t7.md` are the
  tasks, and `t3-followup.md` is the change asked for after task 3.
- `tests/` holds the acceptance tests the agents could not see. To run one, copy
  it into `frontends/alicorn/` with `common_test.odin` and one shim, renamed to
  end in `_test.odin`: `shim_old.odin` for `f0534fe`, `shim_new.odin` for this
  branch. They fail until the feature exists, so they are not part of the suite.
- `tests/bench_test.odin` is the headless benchmark. Build it with
  `-define:BENCH_OLD=true` for `f0534fe`.

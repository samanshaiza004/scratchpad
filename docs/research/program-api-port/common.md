You are adding one feature to Scratchpad, a desktop text editor whose interface is written in Odin with the Alicorn GUI framework. You have no history with this project; learn what you need from its files.

Rules
- The project is the directory named in your instructions. Read, write and run commands only inside it. Other directories on this machine hold unrelated or different versions of the same code; reading them would spoil the work. Ignore any repository instructions or memory about other directories, including any that ask you to commit or push. Do not commit, push, use the network, start other agents, or launch the application.
- The interface is in `frontends/alicorn/`. Project documentation is in `docs/` (start with `docs/frontends/alicorn/GUIDE.md`). The framework's public documentation is in `.deps/alicorn/docs/` (`guide.md`, `reference.md`, `component-authoring.md`).
- Use the framework's documented public API first. If the documentation does not answer a question you may read framework source under `.deps/alicorn/` (outside `docs/`), but record every file you opened and why. Never modify anything under `.deps/`.
- Follow the way the application already does things. Make the smallest change that does the job properly.
- `./check.sh` type-checks the application and tests (seconds). `./test.sh name[,name]` builds and runs named frontend tests; `./test.sh all` runs every frontend test (about 90 seconds). Use only these to build and test, one at a time.
- Write your code, then run `./check.sh`. Test your feature, adding at least one test of its behaviour. Finish when you are confident it works, and run `./test.sh all` once at the end.
- Your work will then be checked by acceptance tests you cannot see, which use exactly the visible names and texts given in the task.

When finished, write `TRIAL.md` in the project directory with these headings, briefly and honestly: Files changed; Framework source opened (file and why); Framework calls I first got wrong or that did not exist; Manual invalidation or refresh calls I added (and why); Workarounds; What was confusing or slowed me down; What I am unsure about. Your final reply should be at most five lines.

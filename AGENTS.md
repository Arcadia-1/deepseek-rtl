# Project operating rules

- The owner's workstation is for editing, reading source, Git and issue tracking only. Never run EDA tools here, even for a version check, a short lint run or a dry run through a build system. Do not run simulations, verification, compiler builds or other heavy jobs here, including in containers.
- Send every EDA task to a colleague through an English GitHub issue. Apply the `simhost` label and include the exact sentence **Please use this for simulation**. Pin the Git commit and list dependencies, commands, expected outputs, pass criteria and known limitations. Reuse an existing work order for the same job.
- Keep issues, comments, documentation updates and code comments in English. Keep issues open until evidence from the shared host supports closure.
- Target the ICsprout55 v2 55 nm ASIC. FPGA routing and FPGA clock targets are outside the active workflow.
- Do not publish model weights, credentials, licensed process views or restricted layout data. Distinguish current results from historical logs and block-level estimates from chip signoff.

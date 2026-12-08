# 版本控制

## 提交与推送

- 每个 lane 完成后提交一次，任务完成时再做一次最终提交，不问用户。lane 只做到本地提交；push、开 PR 归主 agent 或集成 lane。
- 配置了 remote 就推送。提交或推送失败时记进 `status.md`，继续任务。
- 每次提交都能编译。几个并行 lane 都往同一个装配文件追加、分开提交编译不过时，合成一次提交，提交信息列出各 lane 的范围。

## 共享工作树上不用的命令

工作树与其它 agent 共享，下面这些会毁掉别人未提交的改动，而未提交的内容 git 里找不回来：

- `git stash push/pop`：可能 pop 到别人的 stash 上。
- `git checkout <file>`、`git restore <file>`：把文件重置到 HEAD，连同别人在这个文件里的改动一起丢掉。
- `git add -A`：把别人的改动带进你的提交。
- force-push、`reset --hard`、改写已发布的历史。

替代做法：

- 回退自己的改动：编辑前 `cp` 备份、之后 `mv` 恢复；或 `git diff > /tmp/<name>.patch` 加 `git apply -R`。
- 读已提交的版本：`git show HEAD:<file>`。
- 提交：只 `git add` 自己改的路径。

`checkout-guard.sh`（PreToolUse hook）会在目标文件有未提交修改时拒绝 `git checkout <file>` / `git restore <file>` 和 `git stash`。工作还是丢了时按 `references/recovery.md` 从会话记录恢复。

## 开 PR

- 快速档、标准档：每个能独立合并的改动一个分支，评审点关闭后各开一个 PR。
- 严格档：各分支的评审点关闭后合到一个汇总分支，汇总测试和汇总评审之后对汇总分支开一个 PR。
- 编排模式下 lane 分支并回 worker 的任务分支，不各自开 PR（`references/orchestration-mode.md`）。
- 基线分支进了新提交：对还没合并的分支试合（`git merge-tree --write-tree`），有冲突的当即把基线合进分支、重跑测试再推。
- 向用户报告 PR 可以合并之前、以及合并之前，先 fetch，两条都成立才算；CI 和评审都过了而分支落后的不算：
  - 基线分支的头是分支头的祖先。不是就把基线合进分支、重跑测试再推。
  - CI 和评审覆盖的是当前的分支头；合进来的基线不用再评审。

## 合并到基线分支

- 只在用户明确指示时做：独立模式下在对话里，编排模式下由编排器在收到 `## Pending Merge Approval` 的令牌后执行，worker 不合并。

## 多 worktree 任务

任务涉及多个仓库时（`ZYZ_WORKTREES`，冒号分隔、主仓库在前；或 reuse-runtime-config 块里的 `worktrees:` 行，见 `references/orchestration-mode.md`），每个仓库在自己的 worktree 和分支上：

- 按仓库分别提交、推送、合并。
- `## SubTasks` 的 `Committed:` 每行一个 `<repo>:<sha>`；最终报告的 `## 变更` 按仓库列出分支、提交和推送结果。
- 只写自己名下的 worktree，不写其它 worker 的。

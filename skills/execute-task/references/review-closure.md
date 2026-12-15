# 评审收口细则

命令都是 `<plugin-root>/hooks/scripts/review-round.sh <cmd>`；以 exit 3 拒绝时照输出做。

## 1. 评审点

- 用 `open` 登记：主路径和每个 lane `--kind main`，附属子功能 `--kind aux`，汇总评审 `--stage aggregate`；`<point>` 用 `[a-z0-9-]+`。
- `--tier` 只能比任务档位更严，降回去要 `--by user`。已关闭的评审点先重新 `open` 再评审。

## 2. 轮次与模式

- 每轮先 `start <point>`（上一轮要已 `result`），输出 `round=<n> mode=full|incremental cross-harness=yes|no`。第 1 轮全量，之后增量；修复改变了结构（换了机制、移动了模块边界）时加 `--full --reason …` 开全量轮。
- 快速档、标准档的 `start` 另输出 `limit=<分钟>m deadline=<时刻>`（快速档 60，标准档 180；`--limit` 可改）并登记到点提醒，见 §7。
- 裁决完运行 `result`（§10）：`N` 被接受的 `blocking` 条数，`M` 其中会改变产品行为的；`R` 评审者报为 `blocking`、被拒绝或降级的；`I` 是 `N + R` 里由上一轮修订带出的（报告的「来源」列）；`P` 这个评审点此刻仍在等用户回答的 `blocking`，含更早轮次提出的，它们不计入之后各轮的 `N`。第 2 轮起 `R`、`I`、`P` 必填，没有写 `0`；更正时所有参数再写一遍。
- 设计评审点的 `start` 给本轮文档存快照（`--docs`，不给时取 `status.md` 的 `- 设计文档:`；每一轮给同一组），第 2 轮起输出 `delta=+<增行>/-<删行> … growing=yes|no` 和 `diff=<路径>`，增量复审用这份 diff。`growing=yes` 是这一轮新写的比上一轮多：派发前按 §5、§6 再看一遍正文。

## 3. 等级

| 等级 | 含义 |
|---|---|
| `blocking` | 在范围内，报告者指得出一条正常流程（设计 `## 场景` 里的一条，或所有人按预期使用时会发生的情况）走到它并出错（设计评审里是走不通）；或者实现违背已批准的设计 |
| `non-blocking:normal` | 在范围内、不会出错的改进 |
| `non-blocking:contrived` | `SKILL.md` `## 范围` 第 1 问之外 |

- 举证在报告者一侧：报 `blocking` 要写出那条流程和出错的那一步，写不出的裁决时拒绝或降级并写明理由。
- 等级只看问题本身，不看解法要不要加机制、改动有多大。
- 改动涉及安全或数据，而设计的 `## 范围边界` 没说有没有对手：标 `requires-user-decision`，问用户。
- 证据缺口（结论缺命令、输出或位置）是补证请求：作者补上，不算发现，不计入 `N`，不开新一轮。
- 改动之外的缺口（`## 范围` 第 3 问）不是发现，不定级、不计入 `N`：抄进 `residual-risks.md`，当前分支照常推进。
- 设计里没写的 B 类细节不是发现，由实现者决定。

## 4. 关闭

`close <point> --outcome passed` 的条件：最近一轮 review-agent 没有报 `blocking`（`blocking=0`、`rejected=0`），没有条目在等用户回答（`pending=0`），本轮跨 harness 的发现都已处置、没有一条被接受为 `blocking`。

被拒绝的 `blocking` 这一轮关不了：下一轮的评审者认可这次拒绝，或重新提出。另外两种关闭由用户在停下时决定（§7）。

## 5. 非阻断发现

- 设计评审的 `non-blocking:normal` 不进设计正文，只记评审历史文件；实现者需要的细节写进 `<task-dir>/impl-notes.md`。不为它们另开一轮。
- 实现评审的 `non-blocking:normal`：不加新机制的发回原 lane 修，主 agent 看 diff、重跑测试后核对，不为它再开一轮；没落地的记进 `## 接受的遗留问题`（§9）。
- 要加新机制（新的表、接口、状态或跨模块规则）才能解决的非阻断发现，先用 `## 范围` 的前两个问题重新核对等级。指得出走到它并出错的正常流程：改判 `blocking`，计入本轮 `N`。指不出或拿不准：等级不变，记进 `## 接受的遗留问题`，不在本任务内做。

## 6. 修复与等用户

- `blocking` 的修复优先不做加法：先在原处解决——把写错的改对，或者删掉、收窄引出问题的东西；这两种都解决不了时才加新的规则或机制。改对和删减不分先后。减掉的是主 agent 自己加的东西时直接做；会缩小用户要的范围时只推荐，由用户决定。
- 要用户定的问题（A 类）裁决完当轮就问：一条消息列完，每条附推荐和它影响的设计部分，记进 `decisions.md` 的 `## 等待回答的问题`，声明 `user --watch`，不停下。
- 不依赖回答的修复照常做，下一轮照常开。依赖回答的部分保持原文：不按推荐项先改，不加批注，派发评审时列出这几处；用户回答后再改，改动进下一轮增量复审。剩下的修复全都依赖回答时才停下等。

## 7. 上限、提前停与超时

轮数上限见 `SKILL.md` 的档位表。标准档的每个评审点（设计、实现、汇总）另有提前停：第 2 轮的 `blocking + rejected` 不为零、且不少于第 1 轮时，不开第 3 轮。

时限到点时 watchdog 叫醒你。报告已经写完（有结论）就照常裁决、`result`；没写完就停掉评审者，运行 `timeout <point>`，照它的输出交给用户。报告里已经写下的发现照常裁决和修复，但不记 `result`。不延长时限接着等，不自动重派。

到上限或提前停时，`start` 拒绝并输出各轮走势、要写的诊断和每个选项的命令。用一条消息交给用户：

1. **诊断**和**剩余 `blocking` 清单**，含被拒绝而评审者仍坚持的。
2. **三个选项和推荐**：
   - **再开一轮**：剩余问题涉及安全或数据、真实路径上的缺陷还在减少、或者修复方案已经明确时推荐。用户批准后 `grant <point> --reason <用户原话要点>`，一次只管一轮。
   - **接受为遗留风险**：逐条记进 `residual-risks.md` 的 `## 接受的遗留问题`，再 `close <point> --outcome residual --by user --reason …`。
   - **拆成加固任务**：清单写进新任务的输入，再 `close <point> --outcome split --by user --reason …`。

## 8. 严格档：收口检查

开第 4、7、10… 轮之前，对刚完成的三轮做一次检查：剩下的 `blocking` 是不是都在正常流程上、是不是在减少。用 `check <point> --outcome <o> --reason …` 记录，并告诉用户结论：

- `continue`、`class-fix`（反复出现的一类问题一次修掉）、`reorder`（把拖住主路径的部分排到后面的 lane，仍在本任务内交付）：开下一轮。
- `escalate`：剩余的 `blocking` 取决于设计没有回答的问题，或者要把内容移出本任务。按 §7 带诊断和三个选项交给用户；用户同意继续后 `grant`。

## 9. 遗留清单

`<task-dir>/residual-risks.md`（`templates/residual-risks.md`），三节，每条一行：`## 后续对抗任务` 收 `non-blocking:contrived`（不修），`## 改动之外的缺口`，`## 接受的遗留问题` 收用户在停下时接受的 `blocking` 和没落地的改进。

## 10. 命令

| 命令 | 作用 |
|---|---|
| `open <point> --stage design\|impl\|aggregate [--kind main\|aux] [--tier standard\|strict --by user]` | 登记评审点，或改档、重开 |
| `start <point> [--full --reason …] [--limit <分钟>] [--docs <path>...]` | 开新一轮 |
| `result <point> --blocking N --rejected R --induced I --pending P [--behavior M]` | 记录本轮结果 |
| `timeout <point>` | 这一轮到时限没有报告，记为超时 |
| `grant <point> --reason …` | 用户批准的额外一轮 |
| `check <point> --outcome continue\|class-fix\|reorder\|escalate --reason …` | 严格档收口检查 |
| `close <point> --outcome passed\|residual\|split [--by user] --reason …` | 关闭评审点 |
| `tier <fast\|standard\|strict> --reason … [--by user]` | 写档位，首次选 `strict` 或改档要 `--by user` |
| `status [<point>]` | 各评审点的轮次和各轮数字 |

不给 `--task <task-dir>` 时作用于本会话的主任务。

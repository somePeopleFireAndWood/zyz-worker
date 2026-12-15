# zyz-worker 架构说明

## 独立模式角色运行时协议

每次 execute-task 派发都拥有一个不可变的命名空间，由 32 字节的显示前缀加上完整的
raw-id SHA-256 构成。改变状态的操作使用一个预先分配的普通锁载体，配合协作式
`fcntl.flock`；自然结束的 DONE 与经裁决的 FINALIZED 在固定 audit pack 中始终是两条
不同的逻辑记录，对读者而言二者都按 terminal-first 读取。

重连观测把四类信号分开：弱心跳、显式的 `probe1-*` challenge/ACK、固定表中的
inflight 调用，以及宿主的 running/interrupt 状态。物理意义上的「无输出」与之正交：
implementation/test 启动时通过固定的 LIVE_INVENTORY 权威发布一份基线，而快照数据
仍归 catalog 所有；Git 的 index/ref/commit 变化不算输出。catalog 清理与发布恢复只
通过有界的 `gc-step` 轮次推进。

**平台边界：** 固定 pack 层的 catalog genesis 依赖 per-vnode mount identity
（Linux `statx(STATX_MNT_ID)`）。macOS 没有等价 API（FSID 无法区分同 FSID 的第二个
mount 实例），因此 Darwin 上所有 tracked-state 操作 fail-closed 为
`genesis-capability-unavailable`：L0 不写实例状态，L3/L4 没有角色观测，
**死角色检测与「终态但未收割」检测在 macOS 上均不可用**（状态文件过期分支、L2 退出门与
prompt 纪律仍然有效，全部保持 fail-open；0.32.0 起，与平台无关的会话静默与 API 错误中断
两条底线在 macOS 上同样报告被 API 错误杀死的角色）。详见 hooks/README.md `## 降级环境`。

本文讲整体架构与主体原理：插件由哪些部件组成、各自的职责边界、以及它们如何协作。不追求逐行细节——具体契约看各文件自身的 in-file contract 块与对应 SKILL.md。

## 一、一句话概括

zyz-worker 是一个「设计先行」的开发工作流插件，提供两层能力：

- **`/execute-task`** —— 执行**一个**已确认的开发任务：设计 → 实现 → 测试 → 评审 → 交付。
- **`/orchestrate-tasks`** —— 调度**一批**任务：分析依赖、并行派发多个隔离的 worker（每个 worker 就是一个独立跑 `/execute-task` 的 claude 进程）、汇总状态、把合并卡在用户显式审批上。

贯穿两者的核心信条只有一条：**长期任务的状态以文件为单一事实源**（`docs/conventions/long-running-state.md`）。上下文负责执行，文件负责记忆。所有跨进程、跨 agent、跨重启的信息都必须落盘；不在盘上的事实等于不存在。

## 二、部件全景

```text
用户
 │
 ├── /execute-task ────────► execute-task skill
 │                            ├─ 主控提示词  skills/execute-task/prompts/main-agent.md
 │                            ├─ 3 个 subAgent  implementation（含 lane 模式）/ test / review
 │                            ├─ 8 个模板  change-note / design-doc / task-status / decisions / review-report / final-report / residual-risks / cross-review-prompt
 │                            ├─ references/  按需加载的专题细则（评审收口、跨 harness、watchdog、恢复、编排模式…）
 │                            └─ watchdog 强制层  hooks/ + monitors/     ← 确定性兜底
 │
 └── /orchestrate-tasks ───► orchestration-scheduling-task skill
                              ├─ 主控提示词  skills/.../prompts/main-agent.md
                              ├─ 1 个 subAgent  orch-driver-agent (L2)
                              ├─ 5 个模板  master-entry / worker-status / monitor / dispatch / question-answer
                              └─ 10 个 bash helper  scripts/orch-*.sh          ← 确定性动作
```

辅助 skill 两个：`git-worktree`（推导 worktree 默认路径）、`clean-tmp`（跨平台清理临时文件 / Docker / 编译缓存）。二者独立可用，不属于上面两条主链。

## 三、execute-task：一个任务怎么走完

### 3.1 角色与硬边界

四个角色，边界是硬的——这是整个工作流质量的地基：

| 角色 | 身份 | 能做 | 明确不能做 |
|---|---|---|---|
| **主 agent** | 当前与用户对话的 agent（**不是** subAgent） | 定档位、协调、写设计文档（快速档写变更说明）、维护状态文件、派发 lane 与评审、裁决评审发现、与用户交互；快速档单 lane 的小改动可以直接改；可以跑只读的验证命令核对 lane 结论 | 其余情况写实现代码或测试；自己做评审 |
| **implementation-agent** | Claude Code subAgent | lane：写实现和测试、自验证（构建、测试、负对照）、做到本地提交 | push / 开 PR / 合并；严格档改 test-agent 为关键机制写的测试 |
| **test-agent** | Claude Code subAgent | 严格档：为设计 `## 关键机制` 列出的机制写测试；可以编译并跑自己刚写的轻量用例 | 改实现；跑完整套件和负对照（由 implementation-agent 跑） |
| **review-agent** | Claude Code subAgent | 拿设计 `## 场景` 的每一条走一遍设计或代码（第 1 轮全量、之后增量），报告走不通的地方 | 改任何文件 |

作者不评审自己的产物：每个档位的实现都由独立的 review-agent 评审。快速档和标准档由一个 lane agent 同时写代码和测试；严格档里设计 `## 关键机制` 列出的机制，测试由 test-agent 写，实现者不改这些测试。

**角色提示词只写三类内容（0.34.0，[design/execute-task-tiers-design.md](design/execute-task-tiers-design.md) §12）：** 流程约束、任务是什么与做到哪里算完、模型无从知道的本环境事实（共享工作树的 git 禁令、只做到本地提交、资源租约、运行时协议词汇、编排模式字段）。「怎么干活」的规则——变异、断言形态、失败归因顺序、空转断言清单、覆盖维度登记、独立复现——在 0.34.0 全部删除，见 3.3 i。实现的完成条件只有四条：构建和测试通过；新测试在改动前的代码上失败（负对照）；`## 场景` 每一条有对应的测试；标准档和严格档覆盖测试计划的单元 / 回归 / e2e。`Tested: true` 的条件是测试通过且负对照有记录。

角色定义存在**两份**：`agents/*.md`（带 YAML frontmatter，Claude Code 真正注册的 subAgent）与 `subagents/*.md`（无 frontmatter 的共享镜像，供 Codex 等其它端或无 subAgent 运行时的环境当角色提示词用）。两份的正文由测试逐字节比对，改一边必须改另一边。

### 3.2 主线流程

```text
§1 启动    建任务目录 + status.md + task-pointer.sh arm 写本会话指针 .zyz-worker/sessions/<session-id>（给 watchdog 上膛）
   ↓       定档位：默认 standard，主 agent 也可选 fast，strict 只由用户指定（review-round.sh tier 写 `- Tier:`）
§2 设计    快速档：每个独立改动一份变更说明（change-note.md），用户确认改法即可，不做设计评审
   ↓       标准/严格档：与用户共同产出设计文档 → 按评审点（主路径 / 附属子功能各一个）评审，
   ↓          review-agent 评审（严格档加其它 harness 的只读交叉评审）；标准档每个评审点最多 3 轮，第 2 轮不收敛或到上限时交用户
   ↓       ★ 设计批准闸门：必须等到用户明确批准才能进实现
§3 实现    能独立合并的改动各是一个 lane（实现 + 测试 + 自验证 + 本地提交），各有分支和评审点；一个改动内部可以按文件扇出
   ↓       完成条件：构建和测试通过、负对照、`## 场景` 每条有测试
   ↓       → review（拿 `## 场景` 逐条走；第 1 轮全量，之后增量；快速档、标准档每轮有时限）→ 修复回同一个 lane → 循环到关闭、提前停、超时或到上限
   ↓       按**依赖图**而非列表顺序调度；并行 ≥2 路先分资源租约
   ↓       多个 lane 合成一个 PR 时（严格档的汇总分支、一个改动内部并行）：汇总测试 + 汇总评审
   ↓
§4 交付    核对总目标 → 评审点都已关闭、汇总测试逐类登记 → 逐条答完交付前清单 →
   ↓          提交推送，快速/标准档每个分支各开一个 PR，严格档对汇总分支开一个 → 出最终报告
   ↓       → awaiting-confirmation，等用户确认才 done
```

### 3.3 几个刻意的设计决策

这些是插件多轮迭代中沉淀下来的、值得单独讲的原理：

**a) 设计→实现闸门是硬等待，不是「问一下」。** 沉默、超时、用户不在，都只能继续等，绝不自行推进。唯一例外是用户事先明确说过「跳过审批」，且该原话被逐字记录进 `## 设计评审 > 设计批准记录`。这条针对的失效模式是：agent 把「用户没回」当成默许，然后一路跑到交付。

**a2) 用户的设计说了算，两个阶段都一样。** 设计阶段主控只做**整理**：把用户描述的流程与结构变成可照做的规格（排步骤、补字段/签名/路径/错误分支/测试点、点出缺口并追问），**不得自行引入用户没描述过的模块、分层、数据流或架构选择**——缺的是设计决策就去问，不能用「记录一条假设」代替。实现阶段则要求**严格照设计文档实现：不缺漏、不违背**（不换机制、不做「等价但更简单」的结构、不加设计没要求的模块或抽象、不重排流程）。任何角色（主控/implementation/test/review）想改模块、流程、接口、数据结构或架构，一律走同一条链：发现者报给主控 → 主控把**问题与选项**交给用户并等待 → 用户同意后才动，随后更新设计文档终态并重派。**先实现后报备是违规**，即使结果更好；「实现不了就静默跳过」是其中最坏的一种，因为它看起来像已完成。这条**优先于**「默认不问用户」——后者只管已批准设计**之内**的评审取舍与失败归因，从不授权改设计本身。实现评审因此也报告实现与已批准设计不一致的地方，这是 blocking。设计里没写的 B 类细节（以后能低成本改回的实现细节）不是发现，由实现者决定。

**b) 「注册制」而不是「必须全做」。** 汇总测试的每个类别都显式写成 `ran: <结果>` 或 `skipped: <原因>`。允许跳过（e2e 烧配额可以跳，跳过前先问用户），但**不允许静默省略**，未登记的类别阻塞交付。原理：真正危险的不是「没做」，而是「没做但看起来做了」。（0.34.0 之前汇总评审的「覆盖维度」也走注册制，随 3.3 i 一起删除。）

**c) 增量输出 ≠ 缩减范围。** 允许把大产出拆成多条消息（提升 API 稳定性），但禁止在恢复卡死角色时压缩交付要求。「只给最严重 3 条」「一句话结论就行」这类措辞被明确列为禁止项——因为一个只报了 3 条问题的评审，看起来和干净的评审一模一样，剩下的问题会一路混进交付。这条由 L5 hook 在派发前机械拦截。

**d) 外部 PR 评审要逐条独立验证。** 收到 PR 上的评审意见时不盲从：逐条独立核实问题是否客观存在，成立的修、不成立的在 PR 上回帖说明理由。每条必须落到「已修」或「已明确拒绝并回帖」，不允许「不回也不改」。

**d2) 跨 harness 交叉评审：多一双眼睛，但依旧逐条独立核实、可拒绝。** **默认只在严格档开启**（0.34.0，[design/execute-task-tiers-design.md](design/execute-task-tiers-design.md) §12.12；含单独升到严格档的评审点和没有 `- Tier:` 的旧任务）：快速档和标准档默认只有 review-agent 评审，用户明确要求时主控直接运行 `cross-review.sh run`（它不看档位）。跑的时机以 `review-round.sh start` 输出的 `cross-harness=yes|no` 为准，严格档是：设计评审每一轮、实现评审第 1 轮（以及 `start --full` 开的全量轮）、汇总评审第 1 轮；实现的增量轮不跑（复盘：实现第 1 轮它独有的真缺陷 39 条，第 2 轮起只有 3 条），`cross-review.sh run … --point --round --mode incremental` 对 impl 评审点直接输出 `status=skipped reason=incremental-round`。跑的时候在派发 review-agent 的同一批次里，由 `scripts/cross-review.sh` 为本机装着的**其它** agent 产品各起一个只读评审会话（主控跑在 Claude Code 就起 `codex exec`，跑在 Codex 就起 `claude -p`；宿主自身永远不重复起——那就是 review-agent）。不同产品的盲区不同，这是它的价值；也正因为它来自外部，它的报告按 PR 评审同一口径处理：逐条、由主控对照真实产物核实后才可接受，不成立的带具体理由拒绝，每条都要落到「接受」或「拒绝 + 理由」。收敛条件（见 g）：review-agent 本轮零 blocking，**且**本轮交叉评审每条 finding 都有处置、没有被接受为 blocking——交叉评审自己的 verdict 既不单独卡住、也不单独关闭循环。它是可选且不阻塞的：没装其它 harness、`ZYZ_CROSS_REVIEW=off`、失败/超时都只记录后继续。会话隔离：只读沙箱/工具白名单、清空全部 `ZYZ_*` 并设 `ZYZ_HOOKS_DISABLE=1`（两端都装了本插件，否则子会话的 hook 会把自己当成本任务的主 agent 写心跳/状态）、默认零 MCP；不跑测试。

**e) 版本控制自治且非阻塞。** 提交/推送自己做，不问用户；失败就记录进状态文件继续走，绝不阻塞。但 merge 到 base 永远需要用户显式指令，破坏性操作（force-push / reset --hard / 改历史）一律禁止。

**f) 设计文档只记终态，修缺陷靠删改而非追加。** 设计文档是**被评审面**，review-history 文件不被评审、不产生 findings、想多长都行——所以留痕的正确载体是后者。实测反例：一次 21 轮设计评审里，主控把「修正缺陷」执行成「追加自我批注」，`design.md` 四轮内 127KB→148KB 而实质技术面无变更，432 行交付规格里堆出 81 处「第 N 轮」/77 处「前版」/21 处「订正」。0.34.0 起模板只保留被后续流程用到的小节（`## 快速审阅`、`## 目标`、`## 范围边界`、`## 场景`、`## 发生时再查`、`## 关键机制`、`## 设计`、`## 拆分`、`## 测试计划`），其余结构由 agent 按任务自己定；`## 场景` 是评审和测试的清单，每条的期望行为同时是验收标准。提示词里只留一句「改就改成新的终态，修订理由写进评审历史」，原来的编辑纪律细则（纠正类 / 缺失类、篇幅持平、清理批注的做法）随 3.3 i 删除。

**g) 评审循环按「正常流程会不会出错」收口，而不是等评审者无话可说。** 以「评审者说没问题了」为收口条件，在难缠的输入上不收敛：每次修复只回应一个构造，下一轮就在同类的下一个变体上找到「理论缺口」。实测：一个报错文本令牌脱敏子任务从第 10 轮走到第 20 轮，后面大量轮次在应对 `__str__` 抛异常、重写 `strip` 的 str 子类、环形上千层异常链；评审自己多次标注 contrived，流程却没有规定何时收口。所以每条 finding 分三级。0.34.0 起含义按范围规则重写（3.3 i）：`blocking` 是报告者指得出一条正常流程（`## 场景` 里的一条，或所有人按预期使用时会发生的情况）走到它并出错，或者实现违背已批准的设计；`non-blocking:normal` 是范围内、不会出错的改进；`non-blocking:contrived` 是范围外，不专门找，顺手看到的在 `<task-dir>/residual-risks.md` 的 `## 后续对抗任务` 记一行。**举证在报告者一侧**：报 blocking 要写出那条流程和出错的那一步，写不出的不是 blocking。0.34.0 之前的「可达性拿不准按 blocking」「升级总是允许、降级要举证」「列举所有调用方才能定为 contrived」三条作废——它们让升级不需要理由。唯一要问用户的拿不准：改动涉及安全或数据，而 `## 范围边界` 没说有没有对手。评审点在 review-agent **本轮报告零 blocking**、交叉评审没有被接受为 blocking 的 finding、也没有待用户决定的问题时关闭；被拒绝的 blocking 不会单凭裁决关闭，要由下一轮 review-agent 认可或重提。

**h) 按风险分档，收口用事先约定的有限退出条件（分档改造，[design/execute-task-tiers-design.md](design/execute-task-tiers-design.md)）。** g 解决了「什么不该阻塞」，但停止条件仍是「评审者找不出 blocking」：复盘里评审循环仍占重型任务活跃时间的 48%–60%，32% 的 blocking 修复没改变产品行为，同量级小改动走 execute-task 的中位时长约是直接开发的 5 倍。所以：(1) **三个档位** `fast` / `standard` / `strict` 决定设计载体、评审轮次上限、关键机制的测试由谁写、默认跑不跑跨 harness 评审（只有严格档跑）；新任务默认标准档，主 agent 也可选快速档，严格档仅用户可选（§16）。档位记在 `status.md` 的 `- Tier:`，定下之后升档和降档都只由用户决定（`review-round.sh` 要求 `--by user`），主 agent 可以建议升档、但不把它列为要用户回答的问题，单个评审点可以单独升档（0.35.1，同一文档 §14）。(2) **依据是已批准的设计**（快速档是 `change-note.md`）：评审拿它的 `## 场景` 逐条走，等级见 g；证据缺口是不开新一轮的**补证请求**，快速审阅漂移不进评审、由主 agent 在批准前按正文重写。(3) **首轮全量、之后增量**：第 2 轮起只核实上一轮被接受的 blocking 已落地、并评审修复 diff；结构性修复后用 `start --full` 改走全量。(4) **上限、提前停与交用户**：快速档 impl 2 轮，标准档 design 3 / impl 3 / aggregate 3；标准档的评审点第 2 轮的 blocking 数（被接受的加被拒绝的）不为零、且不少于第 1 轮时提前停，不开第 3 轮。到上限或提前停时不悄悄关闭也不自动继续，带诊断（各轮 blocking 走势、各轮修订量、本轮 blocking 的来源、剩余的属于结构类还是细节类）交用户三选一（再开一轮 → `grant`；接受为遗留风险 / 拆成加固任务 → `close --outcome residual|split --by user`）；修复方案已经明确的 blocking 在再开的一轮里落实并增量复审，不带进下一个阶段；严格档不设上限，但开第 4、7… 轮前要有收口检查记录，结论为 `escalate` 时带同样的诊断交用户，用户授权后才能继续。(5) **机械化**：这些规则不再只写在提示词里（收口检查原来 6 个该做的点只做了 1 个），由 `review-round.sh` 记账并拒绝越限的轮次，由 `review-gate.sh` 拒绝没有记录在案的评审派发。(6) **每轮修订的量要逐轮变小**（0.34.0，同一文档 §11）：0.33.0 之后第一个标准档任务的设计评审没有收敛，新问题主要出在上一轮修订新写的文字里——设计文档是散文，没有编译器和测试裁决，放宽上限解决不了。所以等级只看问题本身、不看解法要不要加机制；设计评审的非阻断发现不进设计正文，只记入评审历史文件，实现者需要的细节写在 `<task-dir>/impl-notes.md`，随 lane 派发，也交给实现评审逐条核对（它不改设计）；非阻断发现要加新机制才能解决时先重新核对等级；blocking 的修复优先不做加法（先在原处解决——把写错的改对，或者删掉、收窄引出问题的东西；这两种都解决不了时才加新的规则或机制；「做减法」的旧说法照字面读会让该直接改对的地方也去找东西删）；要用户定的问题裁决完马上问，依赖回答的部分在回答前保持原文。`review-round.sh` 为此记录每轮的 `induced`（上一轮修订带出的 blocking）、`pending`（仍在等用户回答的 blocking）和设计文档的修订量 `delta`，修订量变大时只告警。没有 `Tier:` 的旧任务全部 fail open，按严格档的旧行为执行。

**i) 提示词只写流程、完成条件和本环境的事实；范围规则替代「找全所有问题」（0.34.0，[design/execute-task-tiers-design.md](design/execute-task-tiers-design.md) §12）。** 依据：一个标准档任务里，对账归类规则在第 2、3、4 轮每一轮都出 blocking，每次都是换一种判据后露出新的边界；用户叫停这块设计（对不上时当场让 agent 查数据）之后，同一分册的 blocking 从 6 条变成 1 条。用户的观察是 agent 倾向给自己出难题、追求完备、想在程序运行之前穷举所有出错情况，评审里倾向把对抗性问题升级；而提示词里「怎么找问题、怎么修、怎么验证」的规则在助长这一点。所以：(1) **范围一节**在 `SKILL.md` 和三个角色提示词里逐字相同（测试比较字节）。它问两个问题：所有人都按预期使用和操作时它会发生吗——会的在范围内（主流程，以及并发、重试、超时、重启、依赖失败、空数据和边界值），要有人做错、有人恶意、或几个互不相关的罕见故障同时出现才会发生的不在范围内，设计的范围边界写明有对手的地方除外；它出错时会不会悄悄造成难以挽回的后果——会的事先设计，出错看得见、当场能查的，设计里写一句「发生时谁、看什么数据来判断」就算完整（设计文档的 `## 发生时再查`）。(2) **评审者的任务是逐条走场景**，不回答「还有什么可能出错」。(3) **删除的规则不迁移到别处**：变异（清单、执行、备份协议）、八种空转断言清单、互补面变异、独立复现、覆盖维度登记、裁决纪律、发现台账的六列格式、声明域推导与调用方兜底、反复出现类别的类级修复规则、设计文档编辑纪律的细则、遗留风险条目的六个字段。删掉后确实不能没有的，做成脚本或 hook，不放回提示词。(4) **体积**：`SKILL.md` ≤ 12,288 字节、`prompts/main-agent.md` ≤ 10,240、`references/review-closure.md` ≤ 8,192、三个角色提示词 5,120–6,144，由测试守住；提示词测试只守脚本解析的字面量、范围一节的逐字相同、体积上限和每条保留规则一个短锚点。

**j) 评审对象小到一轮看得完；改动之外的缺口不挡这次的改动（0.35.0，[design/execute-task-tiers-design.md](design/execute-task-tiers-design.md) §13，issue #32–#36）。** 依据是同一个会话里的三段：四块改动并进一个 114 个文件的 PR 时，第 1 轮评审 54 分钟、第 2 轮 69 分钟没有报告；用户定了做法、同一批后续改动拆成每件一个分支之后，11 轮评审里 10 轮在 9–27 分钟内交回，10 个评审点第 1 轮都没有 blocking。没交报告的评审者都没有卡死，只是一直在读代码、做实验，从没开始写。所以：(1) **范围一节加第 3 问**：它是这次改动带来的，或这次的规格要求的吗？都不是的是改动之外的缺口，在正常流程上也不在这次改，记一行、当次报给用户、用户点名才另开 lane 做（标准档里不修它主流程就走不通的除外，严格档不问这一问）。它不是发现，不定级。(2) **能独立合并的改动各是一个 lane**，各有分支、规格和评审点，改到同一个文件也不合并、不排队；快速档、标准档各开各的 PR，严格档合到汇总分支后开一个。(3) **评审轮有时限**（快速档 60 分钟，标准档 180 分钟）：`review-round.sh start` 把它登记成一条 `wait` 声明，到点由 watchdog 叫醒主 agent，没有报告就 `timeout`，由用户定再评一轮还是按现有验证继续——不硬等、不自动重派、不悄悄放行。(4) **e2e 环境由工程提供**，工程没有说明时当次告诉用户，不自己搭替代环境。(5) **压缩之后找回规则**：那个会话两天里被压缩了 6 次，之后没有再完整读过两份常驻提示词；`compact-restore.sh` 在压缩后向主 agent 点名要重读的文件。

## 四、watchdog 强制层：为什么需要，怎么分层

### 4.1 动机

提示词纪律会滑坡。实测的三类失效：主 agent 忘记刷状态文件、派了角色但结果被静默丢弃、活没干完就结束回合。更麻烦的是 subagent 被 API 错误杀掉时 `SubagentStop` 根本不触发——纯提示词无法察觉。

所以 0.13.0 加了一层确定性兜底。**原则：提示词纪律仍是主行为，watchdog 只是兜底**；整层缺失（策略禁用 hooks、平台不支持 monitors）工作流也照常跑。

**长期设计方向：agent 主导，插件做工具与保障者。** 正当的安静场景穷举不完，0.25～0.31 每补一种就硬编码一条豁免，规则互相叠加、彼此冲突。所以判断「任务为什么安静」的权交给主 agent——它用阶段和声明（`expect.sh`）表达意图；插件提供这些工具，同时作为监测者与保障者观察主 agent 改不了的事实、守住它覆盖不了的不变量。允许误报，但每条告警都必须能被正确清除。遇到新场景先问「主 agent 能不能声明它」，再考虑写代码。完整论述、告警目录、平台能力与现状梳理见 [design/watchdog-design.md](design/watchdog-design.md)。

### 4.2 七层

| 层 | 载体 | 触发点 | 干什么 |
|---|---|---|---|
| **L0 心跳** | `heartbeat.sh` + `subagent-track.sh` + `api-failure.sh` + `teammate-track.sh` | 每次工具调用（Pre/PostToolUse，同步）；SubagentStart；StopFailure；TeammateIdle | 把「存活」变成干活的**副作用**，而不是需要记得做的事。任何 agent（含 teammate）的工具调用都写会话活动 `runtime/activity`；主角色更新固定 PACK_HEADER；动态角色更新固定 START/HEARTBEAT 逻辑记录；API 错误中断落成 `runtime/api-failures/` 记录；agent-team teammate 每轮的开始 / 结束和它起的后台任务落成 `runtime/teammates/`（空闲的不算执行者） |
| **L1 新鲜度提醒** | `status-freshness.sh`、`post-agent-flush.sh` | PostToolUse | 状态文件在活跃阶段过期时注入提醒；收到 subagent 结果后提醒先落盘再派下一个。纯建议，带冷却。**每次工具调用只出一条**：Agent 返回归 `post-agent-flush`（措辞更具体、阈值更紧），其余归 `status-freshness` |
| **L2 子 agent 退出门** | `stop-gate-subagent.sh` | SubagentStop | 最终消息过短就拦一次，要求先给正式报告（主 agent 才有东西可落盘）。最多拦一次，不会循环 |
| **L3 后台看门狗** | `monitors/watchdog.sh` | 会话启动即常驻（`when: always`） | 定时扫心跳与状态文件 mtime，发现问题输出一行通知**唤醒**主 agent。这是唯一能抓住「被 API 错误杀死」的层。**兜底**再加一支「终态但未收割」扫描：某角色已到终态（DONE/FINALIZED）但主 agent 自那以后一直空闲（完成通知被丢），定时唤醒它去读结果——补 L4 抓不到的「角色在主 agent 空闲之后才终态」一例。0.32.0 起再加两条与平台、角色类型无关的**底线**：会话静默（活跃任务整个会话 `silence-sec` 没有任何工具调用且无声明）与 API 错误中断（subagent / teammate 的 StopFailure 记录，每条报一次） |
| **L4 主 agent 停止门** | `stop-gate-main.sh` | Stop | 派出的角色看起来死了、或状态文件严重过期时，阻止主 agent 就这么闲下来。**主层**再加「终态但未收割」拦截：角色已终态、结果已落盘，但主 agent 自完成起零动作（`main_heartbeat_epoch<=terminal_epoch` 且 `status.md` mtime`<=terminal_epoch`）时拦一次，点名结果所在，逼它先读再落盘——同步、不依赖会丢的完成通知，故为主层 |
| **L5 派发范围守卫** | `dispatch-scope-guard.sh` + `review-gate.sh` | PreToolUse（`Agent` 等派发工具） | 唯一**事前**层：检查派发提示词是否在压缩角色交付范围，是则 deny（除非同一提示词承诺了补齐剩余部分）。启发式匹配，三重防过度拦截：否决式表述免疫、引号内容不算下达指令、上限必须挂在评审交付物名词上。派发给 review-agent 的增量轮（`mode=incremental`，经 `review-round.sh` 核实）放行，它不是缩范围。同组的评审轮次闸门 `review-gate.sh`：任务有 `Tier:` 时，评审派发要带与最新一轮一致的 `review-point=… round=… mode=…` 行和评审点生效档位的 `Tier:` 行，否则 deny 并写明要先运行的命令 |
| **L6 共享树回退守卫** | `checkout-guard.sh` | PreToolUse (`^Bash$`) | 拦截会摧毁**他人未提交成果**的 git 回退：`checkout/restore` 指向有未提交改动的文件、以及移动状态的 `stash` 形态。deny 消息里给出安全替代（改前 cp 备份、`git show HEAD:<file>` 只读、`git apply -R`）。源自真实事故：变异测试回退用 checkout 连带删掉另一 agent 约 5000 字符守卫代码，且 build 全绿 |

### 4.3 关键机制

- **上膛靠指针，指针按会话区分。** 所有 hook 都先找 session cwd（及 session 项目目录）下**本会话的** `.zyz-worker/sessions/<session-id>`（一行一个任务）；拿不到任何会话 id 时才看共享的旧指针 `.zyz-worker/current-task`（有会话 id 却没有自己指针的会话从没在这里 arm 过，读它只会挂到别的会话的任务上）；再看进程启动前导出的 `$ZYZ_TASK_DIR`；都没有，整层静默 no-op——包括 watchdog 不再报"未启用"（它随每个会话启动，目录里的任务说明不了本会话在跑 execute-task；"没 arm"的提示改由 status-freshness.sh 按本会话自己对 status.md 的修改给出）。主 agent 在 §1 用 `task-pointer.sh arm` 写它。会话 id 来自 hook 输入的 `session_id`（实测 subagent 的 hook 里仍是父会话 id），watchdog 没有 hook 输入，用 `$CLAUDE_CODE_SESSION_ID` / Codex 启动器传入的 `$ZYZ_SESSION_ID`。**为什么按会话（issue #23）**：旧指针每个目录只有一份，同目录两个会话各跑 execute-task，后来者要么覆盖（先来者的 watchdog 悄悄挂到新任务上），要么不写（自己失效），两种都没有任何提示；而「多个指针、由 watchdog 挑一个」正是下面 #18 那种推断——归属只能靠会话身份。**踩过的坑（两个方向都踩过）**：本插件自己的 `git-worktree` skill 把 worktree 建在主 checkout 之外且不 cd 进去，于是任务在 worktree 里跑、指针也写在那里，而 session cwd 在主 checkout——**六层全部空转**（`runtime/` 从未创建、两个死掉的 subagent 无人上报、空闲闸门放行），而且外部完全看不出来（issue #5）。为此曾加过「兄弟 worktree 兜底」，结果反向翻车：同仓两个并发任务时，指针落空的会话**吸附到另一个会话的任务**，看门狗随即以命令式告警＋Stop 闸门推着主 agent 往不属于自己的 status.md 写「当前进度」（issue #18）——兜底把「确定性失败（静默，且已有 §1 armed 检查兜住）」换成了「概率性错挂且外观可信」，是最坏的交换，已删除。现行契约：任务目录不在 session cwd 下时指针内容**必须是绝对路径**（`task-pointer.sh` 一律写绝对路径）；编排场景用 `$ZYZ_TASK_DIR`；解析器**刻意不做任何搜索**（既不枚举兄弟 worktree，也不向上遍历——默认布局的祖先链会经过 `$HOME/.zyz-worker`，一个游离指针就能捕获 `$HOME` 下所有 session）。
- **阶段分类：终态与 design 先排除，再匹配活跃。** 强制层只在活跃执行阶段（implementation/testing/review/delivery）出声，但活跃匹配用的是子串通配，两个方向都翻过车：`*review*` 曾把 `design review` 当活跃，让 L4 在 §2 的设计批准闸门——工作流唯一要求无限期等人的闸门——推着主 agent 行动；`*deliver*` 曾把 `delivered` 当活跃，对永远不会再写状态的已交付任务无休止告警（#18 现场删指针的诱因正是想止住这种告警）。现行实现 `zyz_phase_terminal` 前缀匹配一组终态同义词（`done`/`delivered`/`completed`/`closed`/`finished`/`cancelled`/`abandoned`，含 `done(delivered)` 这类注记形态），`zyz_phase_active` 先排终态、再排 `design`、最后才匹配活跃；design 阶段排除的只是催主 agent 行动的检查（L1、L4、无执行者），L3 仍然兑现它在等的东西——逐角色发现、声明的 `wait`、停下时有执行者在跑的会话静默（`zyz_phase_design`，#30）；同一判定也让完结任务的遗留目录不再触发假的 NOT ARMED。
- **看门狗输出是兜底,不是神谕。** 它既可能漏报（#9：`.done` 已写但投递失败）也曾误报过别人的任务（#18）。所以主 agent 收到点名 status 文件/任务目录的告警,先核对该路径属于本会话的任务（指针或 `$ZYZ_TASK_DIR` 所指），不属于就不写——往另一个会话的 status.md 写「当前进度」等于伪造那个任务的事实源——只向用户报告归属不符。
- **「未武装」必须可见。** 一个没上膛的看门狗和一个健康安静的看门狗从外部无法区分。主 agent 在 §1 arm 之后用 `task-pointer.sh show` 确认本会话解析到了这个任务，解析不到就告诉用户 watchdog 未生效（0.34.0 起的做法，[design/execute-task-tiers-design.md](design/execute-task-tiers-design.md) §12.10 第 3 条）。它发现得了指针放错位置，发现不了 hooks 被整体禁用；更强的确认——通过只读 fixed-pack observer 看 PACK_HEADER 中的 `main_heartbeat_epoch` 是否在推进——留在 `skills/execute-task/references/watchdog.md`。两端均使用同步心跳 hook，避免 Codex 当前跳过 async hook 导致整层假装已武装。
- **固定 START 存在、无 DONE/FINALIZED、HEARTBEAT 仍在推进 = 该角色还活着，不要重派。** 这条同时是「存活 agent 登记表」——恢复会话据此区分「死了产出丢了」与「还在跑」，避免把新 agent 派进同一工作区与存活的原 agent 撞车。observer 无法验证 catalog/runtime 时只能报告 tracking unavailable，不能把静默当成健康。
- **全部 fail-open。** 缺输入、缺 JSON 解析器（jq/python3）、写失败，一律静默 exit 0（畸形 JSON、空 stdin、无指针三种输入均已实测退出 0）。兜底层绝不能拖慢或弄坏它保护的流程。
- **输出形状按事件类型区分。** `PostToolUse` / `PreToolUse` 这类注入或拦截，输出 `hookSpecificOutput` 且其中 `hookEventName` 必须与注册的事件一致（前者带 `additionalContext`，后者带 `permissionDecision`）；而 Stop / SubagentStop 两个停止门禁输出的是**不带**事件名的 `{decision:"block",reason}`——这是该事件族的约定，不是漏写。
- **五个逃生开关。** `ZYZ_HOOKS_DISABLE=1` 关整层、`ZYZ_SCOPE_GUARD_DISABLE=1` 只关 L5 范围守卫、`ZYZ_REVIEW_GATE_DISABLE=1` 只关评审轮次闸门、`ZYZ_CHECKOUT_GUARD_DISABLE=1` 只关 L6（两者的匹配都是启发式的——用 shell 解析 shell 无法完美——必须留单独开关）、`stop_hook_active` 让已被拦过的停止直接放行。
- **底线检查只依赖所有平台都有的事实（0.32.0）。** 逐角色检查要 fixed-pack（macOS 不可用）和角色名 matcher（用 `name` 派发的 teammate 匹配不上）；「无执行者」只信 Stop 时宿主的后台任务列表，列表里挂着死掉的 teammate 时永远不响。11-19 的真实事故就是这三者同时失效：一个评审 teammate 撞 402 死掉，列表里挂着 16 条，整个会话 6.5 小时没有一次工具调用，没有一层发声。所以加了会话静默（看 `runtime/activity`，任何 agent 的工具调用都会写）和 API 错误中断（StopFailure 落盘——宿主忽略该 hook 的输出，之前它只发了 IM）。顺带修正了 main-state 的语义冲突：`idle_prompt` 每次停下后都会来，不再记成 `awaiting-user`；Stop 一律记 `idle`。
- **阈值分层且可调。** L3 的角色静默阈值（1200s）刻意高于 L4（900s），因为 L3 无法交叉验证 `background_tasks`，而健康角色可能长时间只思考不调工具——所以 L3 的措辞是「请核实」而不是「立即重启」。全部通过 `ZYZ_*` 环境变量可调，`ZYZ_HOOKS_DISABLE=1` 关掉整层。
- **多层管同一条不变量不是冗余，是递进升级阶梯。** 状态文件新鲜度有三层管：600s 注入提醒（纯建议）→ 1200s 停止门禁（拦住 idle）→ 1800s 后台监视器（唤醒会话）。角色存活有两层：900s 停止门禁 → 1200s 监视器。每层阈值不同、触发点不同、手段强度不同（提醒 < 阻止 < 唤醒），后一层只在前一层已经失效时才够到。看起来重复的地方，实际是「先轻后重」。
- **两个停止门禁都不会死锁。** 二者都先检查 `stop_hook_active`：该标志为真意味着本次停止已经被拦过一次，此时直接放行。所以每次停止最多拦一次，不存在反复阻止的活锁；再叠加冷却戳限流。
- **同步层性能要可控。** 当前 Codex 会跳过 async hook，因此心跳与 `status-freshness.sh` 都是同步的。成本来自 `zyz_get` 每读一个字段起一个 `jq` 进程；真要降本应在 hook 脚本里一次性取全部字段，不要在命令替换子 shell 中做无效缓存。
- **`when: always` 而不是 `on-skill-invoke:`（踩过的坑）。** 后者按**精确字符串**与「发出的 skill 名」比对，而同一个 skill 以插件加载时发出的是**带限定名**的 `zyz-worker:execute-task`、以项目模式使用时发出的是裸名 `execute-task`——一个字面量覆盖不了两种安装方式，原先写的裸名在正常插件安装下**从未 arm 过**。`watchdog.sh` 本身以指针为门，所以恒久 arm 与按需 arm 效果等价，代价只是一个休眠进程。教训：手动跑脚本只验证脚本逻辑，**不验证宿主是否真的把它挂上**。
- **门禁的指令必须是「能被执行后清掉触发条件」的。** L4 从 fixed-pack observer 读取实例状态；干净退出由 SubagentStop 提交 DONE，确认的 API-kill 由 `finalize` 提交 FINALIZED，持久诊断则走 matching `reconcile-*`。门禁从不要求手删 runtime inode，也不把仅写 `status.md` 当作终态证据。
- **长度阈值按字节量，不按 `${#var}`。** bash 的 `${#var}` 在 UTF-8 locale 下数字符、在 `LC_ALL=C` 下数字节——同一条消息两种读数。一份完整的 45 字中文报告按字符只有 45、低于阈值 80 会被当成「太短」拦掉，而它其实有 135 字节。已改为数字节（与 locale 无关），阈值按字节校准。
- **启发式守卫必须防「误伤自己」。** L5 靠措辞匹配，最初把**引用**某句上限措辞当成**下达**该措辞——于是「写个测试断言 `"limit to 3 findings"` 会被拒」这类工作被守卫自己拦住，而在本仓库里给这个守卫写文档/测试/CHANGELOG 恰恰是常规工作。现在上限只在**去掉引号内容后**的文本里匹配（否决式表述仍读全文，所以引号里的否决依然有效），且上限必须挂在 `findings|issues|problems` 这类评审交付物名词上——否则「每页不超过 3 条 items」「重试上限 3 次」这种正常业务需求也会被拦。留了一个明知的取舍：整条提示词就是一句带引号的上限时会放过。
- **测试载荷必须正确转义，否则会「假绿」。** T7 原先把提示词直接拼进 JSON 字符串，一旦 fixture 里含 `"` 就产出非法 JSON，守卫 fail-open 放过，断言于是「通过」了——但通过的原因是错的。现在用真正的 JSON 编码器构造载荷，并且在加新 fixture 前先确认 23 条既有的上限 fixture 经转义路径仍然被拒。
- **簿记与任务状态分离。** `<task-dir>/runtime/` 下的 fixed packs、catalog 与冷却戳都是 watchdog 自己的簿记，不是任务状态；所有状态变更经受支持的 helper 完成，绝不手改。

### 4.4 fixed-pack 运行时：watchdog 的状态载体

前面反复出现的 observer、fixed pack、PACK_HEADER、catalog、「存活登记表」，底座都是同一个部件：`hooks/scripts/runtime_state.py`（纯标准库 Python，无第三方依赖；`runtime_native.py` 是其可选的加速实现，同一契约）。它是 L0 心跳、L3/L4 观测、存活判定与终态收割的**单一状态源**，落在 `<task-dir>/runtime/` 下，属于 watchdog 自己的簿记（§4.3 末条），不是任务状态。

**为什么是「fixed-pack」而不是普通 JSON 文件。** 这一层的写入者是 hook——它们在工具调用的同步路径上运行、可能被 API-kill 在任意点打断、且多个角色并发写。变长 JSON 的「读-改-写」在这三种压力下不安全（半写的文件、并发覆盖、崩溃后残留半条记录）。所以状态被压成**定长槽位的二进制 pack**：每条记录（PACK_HEADER 主心跳、每个动态角色的 START/HEARTBEAT/DONE/FINALIZED 记录、catalog 目录项、event receipts）都是预分配的固定字节区，配 self-checksum 与代际号，用 `fcntl.flock` 协作锁 + 原子 pwrite + datasync 落盘。崩溃恢复读取时按代际选最新完整记录、丢弃半写的——这正是 T45–T52 门禁反复注入 SIGKILL 要验证的不变量。

**承载什么（读者视角）：**

| 记录 | 谁写 | 用途 |
|---|---|---|
| PACK_HEADER 主心跳 | L0 `heartbeat.sh`（Pre/PostToolUse） | `main_heartbeat_epoch`——主 agent 存活与「未武装可见性」（§4.3）的判据 |
| 动态角色 START/HEARTBEAT | L0 `subagent-track.sh`（SubagentStart）+ 心跳 | 「存活登记表」：START 在、无终态、HEARTBEAT 仍推进 = 该角色还活着，别重派 |
| 终态 DONE / FINALIZED | SubagentStop 提交 DONE；确认的 API-kill 走 `finalize` 提交 FINALIZED | terminal-first 读取；`terminal_epoch` 是 L3/L4「终态但未收割」检测的时间锚 |
| catalog + event receipts | 受支持的 `gc-step` / `reconcile-*` helper | 快照数据的 catalog-owned 归属、发布恢复、reconcile-stop 的幂等终态权威 |

**observer 是只读投影。** L3/L4 与 §1 的「确认已武装」都不直接解析 pack，而是走 observer（`_fixed_instance_observation`）拿一份只读快照：group/角色状态、各 epoch、terminal_epoch、inflight。observer 无法验证 catalog/runtime 时报告 tracking-unavailable，**绝不把静默当健康**（§4.3）。

**平台边界（呼应文首）。** catalog genesis 依赖 per-vnode mount identity（Linux `statx(STATX_MNT_ID)`）；macOS 无等价 API，故 Darwin 上整个 fixed-pack 层 fail-closed 为 `genesis-capability-unavailable`——L0 不写实例状态、L3/L4 无角色观测、死角色与「终态但未收割」检测均不可用（状态文件过期分支、L2/L5/L6 仍有效且 fail-open）。

**穷尽验证靠 T45–T52 门禁。** 这个运行时的崩溃恢复语义细到「在每个持久化屏障处 SIGKILL、重放必须要么干净前滚要么 fail-closed 零效应、且终态重放逐字节幂等」。`test-watchdog-hooks.sh` 的 T45–T52 族就是对这套不变量的逐屏障穷尽注入（236 项，覆盖发布/PREVIS/retirement/dense-compaction/reconcile-stop 等崩溃矩阵），在 source-fresh 的 Linux 容器里跑。它的意义不在数量，而在**把运行时对崩溃恢复语义的每一个隐性假设都逼成一条显式断言**——多轮收敛暴露并修掉了 6 个真实的生产不变量缺陷（identity 摘要含易变分配态、retirement 前置存在性、链容量上界、compaction 完成态分类、scratch 权威名与代际调和、reconcile-stop 重放 epoch）。

## 五、orchestration：三层调度

### 5.1 为什么分三层

交互式驱动一个 worker 的 tmux pane（起 claude、过启动确认页、救活卡住的 worker）**又重又吵**：需要反复 `capture-pane` 看屏、`send-keys` 发键。如果把 N 个并行 worker 的 pane 驱动全塞进一个上下文，这个上下文会被瞬间污染，真实并行度反而被拖垮。

所以：**把唯一那件重活隔离到每 worker 一个短命 subagent，廉价的只读轮询留在主循环内联。**

### 5.2 三层职责

| 层 | 是什么 | 能碰 pane 吗 | 职责 |
|---|---|---|---|
| **L1 orchestrator** | 用户面对的主 agent，单例，持 `<list-dir>` flock | **绝不** | scan → analyze(依赖) → plan → dispatch → poll(内联只读) → project → gate → notify → report |
| **L2 orch-driver-agent** | 短命 subAgent，**按需**派发（不是每 tick） | **唯一能碰** | 就一个 worker：起 claude（bypass 模式）、过确认页、发 `/execute-task`、卡住时保守干预、写 `monitor.md`、返回一行 |
| **L3 worker** | 独立 tmux window + 独立 claude 进程跑 `/execute-task` | 被驱动 | 自带主 agent + 三个 subAgent，在自己的 worktree 里走完整流程。对 L1/L2 **不可见** |

一个 worker = **1 个 tmux session + n 个 git worktree（每仓一个，单仓时 n=1）+ 1 个完整 claude 进程**。

### 5.3 通信全靠文件

没有任何跨 agent 的内存共享：

```text
L1 ←→ 文件(<list-dir>/…) ←→ L2      L2 写状态文件，L1 读
L1 ←   返回值(一行)      ←  L2      L2 退出时返回
L2 ←→ tmux(send-keys/capture) ←→ L3  进程外驱动，不是 agent 嵌套
L3 ←→ 文件(自己的 worktree + worker-status.md)
用户 ←→ tmux attach ←→ L3            Q&A 直连，绝不经过 L1/L2
```

文件所有权是单写者的，这是避免写竞争的关键：

| 文件 | 写者 | 读者 |
|---|---|---|
| master entry `tasks/<id>.md` | orchestrator + 用户 | 二者 |
| `worker-status.md` | **仅 L3** | L1 / L2 |
| `monitor.md` | **仅 L2** | L1 |
| `dispatch.md` | spawn(Phase-1) + check(Phase-2) | L1 / 运维 |
| `heartbeat` | pane 内心跳守护进程 | L1 |
| `question.md` / `answer.md` | worker / 用户 | 用户 / worker |

### 5.4 几个刻意的边界

**a) L1 从不代答。** worker 需要用户时，L1 只播报「task X 需要你去 window Y」，**绝不转发问题内容**。用户自己 attach 上去跟 L3 直接对话。理由：转发 Q&A 会把 L3 的任务内部细节泄进 L1 上下文，也会让用户的回答经过一次有损转述。

**b) 什么叫「内部」。** L3 的设计文档、SubTask 状态、实现/测试/评审文件、`question.md` 的**正文**，L1 和 L2 都不读。而 `worker-status.md` / `dispatch.md` 是 L3 的**向上投影**（阶段、等待态、绑定信息），两层都可读——它们是权威的整体状态源。

**c) 一切交付动作都要显式 token。** orchestrator 绝不自行 merge / 改状态 / 清理。用户在 `## Pending Merge Approval` 写 token：`confirmed`（转达确认→worker 自己写 `phase=done`→L1 镜像成 `completed`）、`merge`（只合不改状态）、`approved`（遗留的原子三合一）、`cleanup-approved`（清 worktree）、`rejected: <原因>`。

**d) `completed` 只能镜像，不能直写。** worker 写 `phase=done` 是唯一来源，L1 只做镜像。这条是为了守住单一事实源——0.6.5 专门retire 了一个直写 `state: completed` 的脚本。

**e) 交付与合并解耦。** `completed` 不再意味着已合并到 base。所以下游任务解锁时不能只看 `completed`，要逐个判断依赖的产出是否真的可用（合进了本任务的 base，还是只活在依赖自己的分支上），必要时把 `base:` 改成依赖的分支来串联。

### 5.5 bash helper：确定性动作层

提示词负责判断，脚本负责动作。10 个 helper，统一约定：`set -euo pipefail` + in-file contract 块；task-id 白名单 `^[A-Za-z0-9_-]+$` 违规 exit 2；缺 tmux/git exit 3；stdout 输出结构化 `key=value`，人类消息走 stderr。

| helper | 职责 |
|---|---|
| `orch-scan-tasks.sh` | 只读列出所有任务条目及其 state/phase/wait-state |
| `orch-spawn-worker.sh` | **只建容器**：每仓一个 worktree + 1 个 tmux session + pane 内心跳 + Phase-1 `dispatch.md`。**从不起 claude** |
| `orch-reuse-worker.sh` | 复用某个**已完成**任务的 session/worktree 集合来承接新任务，而不新建容器；同样从不起 claude |
| `orch-build-env.sh` | 打印 Go 构建 I/O 优化片段（`GOTMPDIR` 走 tmpfs + `GOFLAGS=-p`），由 spawn/reuse 注入 pane |
| `orch-worker-mcp-args.sh` | 打印 worker 的 MCP 隔离 CLI 参数（`ZYZ_WORKER_MCP` 策略；默认 `--strict-mcp-config` = 零 MCP），spawn/reuse 快照进 `dispatch.md`，L2 启动命令与恢复 `--resume` 同用一份快照 |
| `orch-check-worker.sh` | 只读探测（文件 + `pgrep`，**不碰 pane**）；顺带惰性补全 `dispatch.md` 的 Phase-2 绑定字段 |
| `orch-heartbeat-daemon.sh` | pane 内常驻，定期刷 `heartbeat`；session 消失即自退 |
| `orch-merge.sh` | 只合并 + 推送，不改 state、不清理 |
| `orch-merge-and-cleanup.sh` | 遗留原子路径：合并 + 写 `completed` + 清理 |
| `orch-cleanup-worker.sh` | 杀 session、删 worktree、归档 runtime 目录（默认 dry-run） |

**spawn 只建容器、L2 才起 claude** 是这层最重要的不变量。理由：起 claude 需要过启动确认页、需要判断就绪，这是「看屏 + 发键」的循环，脚本做不可靠（早期版本的 `--auto-start` 就是因此被废弃的）。而 claude 必须**恰好起一次**——L2 靠开工前 `capture-pane` 看屏做幂等，L1 靠 `monitor.md` 的 `claude-started` 与 `dispatch-bound` 在重启后避免重复起。

### 5.6 崩溃恢复的原理

`dispatch.md` 把 tmux session/pane 绑定到选定 agent runtime 的 session-id 与 transcript 路径。**Phase-2 字段惰性填充**：Claude 从 PID pointer + `~/.claude/projects` 发现，Codex 从 `~/.codex/sessions/**/rollout-*.jsonl` 首行 `session_meta` 按物理 cwd 和 spawn 时间发现。generic 字段是 `agent-pid` / `agent-session-id`，同时保留 Claude 命名别名以兼容旧数据。

四种恢复情形按 `session-alive` × `dispatch-bound` 两个信号区分：session 活着就 attach；session 死了但绑定完整就 `claude --resume`（**必须带 `--plugin-dir`**，否则 transcript 恢复了但插件没注册，`/execute-task` 会变成 Unknown command）；只有 Phase-1 则无可恢复状态，清理重派；`dispatch.md` 整个缺失则看 session 是否还活着来判断。

### 5.7 调度节奏

L1 每 tick 按 7 分支决策树选下次唤醒间隔（120s 逼近完工 / 180s 有 stale / 270s 等用户 / 600s 全健康 / 120s 有未分析 / 1800s 全空闲 / 120s 未知待查），然后**在会话内**用 `ScheduleWakeup` 自我调度。默认裸 `/orchestrate-tasks` 就是自动轮询；`/loop` 是可选的显式替代；`ZYZ_ORCH_ONCE=1` 强制单次。刻意避开 300s（提示缓存边界）。

## 六、多端与打包

同一套根级资产供两端复用，各端只有自己的清单：Claude Code 读 `.claude-plugin/plugin.json` 并在根级找 `agents/` `commands/` `skills/` `hooks/`；Codex 读 `.codex-plugin/plugin.json` 并只用根级 `skills/`。`.claude/agents` 与 `.claude/commands` 是指向根级目录的符号链接，让本仓库既能当插件加载、也能直接当项目使用。

Codex worker 通过 `scripts/orch-agent-runtime.sh` 使用 `codex -C` / `codex resume`，Claude 使用 `claude --plugin-dir` / `claude --resume`。hooks 命令按官方 `PLUGIN_ROOT` → orchestrated `ZYZ_PLUGIN_ROOT` → `CLAUDE_PLUGIN_ROOT` → legacy/non-canonical `CODEX_PLUGIN_ROOT` 解析已安装插件根；unset 与 empty 都继续回退，全部缺失时成功 no-op，绝不从 worker cwd、源码 checkout 或 marketplace 路径猜测（Codex 0.147.0 会把裸 `./hooks` 相对 worker cwd 解析）。命令同时匹配两端工具名；Codex `SessionStart` 同步 hook 只负责快速拉起脱离的诊断 scanner，不宣称具有 Claude monitor 的会话唤醒能力。

`scripts/pack.sh` 以 `git ls-files` 为唯一装箱清单（天然排除未跟踪与 gitignore 的内容），版本号取自 `.claude-plugin/plugin.json`。普通文件读取当前工作树字节；tracked symlink 则作为 symlink entry 保存其精确 target，不能解引用成目标内容或空目录。

## 七、测试策略

下列可执行套件全部是「跑完不早退」的风格，最后汇总通过数。除 `test-e2e-layered.sh` 外的默认模式是纯静态/单元或本地 smoke，不需要模型 API 配额，可随时全跑：

| 套件 | 覆盖 |
|---|---|
| `test-orchestration-helpers.sh` | 最大的一份。helper 的退出码契约、`dispatch.md` 字段集、复用前置校验与**退出码优先级**、多仓 merge、文档关键串、`agents/`↔`subagents/` 四对镜像逐字节相等 |
| `test-no-executor.sh` | #24 的声明驱动 watchdog：无执行者（L3/L4）、`expect.sh` 的每种声明与拒写、observing 阶段、Tune、L2「以等待收尾」 |
| `test-main-state.sh` / `test-main-state-e2e.sh` | 主 agent 状态机：事件映射、压制门是纯字符串比较（无 TTL）、notify 的 origin 分流、交付 IM 与设计闸门兜底；e2e 版驱动真实 hook 链 |
| `test-idle-teammates.sh` | 空闲的 agent-team teammate 和它起的后台任务不算执行者：Claude Code 2.1.251 实测 hook 载荷的回放、描述映射（含 UTF-16 截断与重名）、L3 的事后扣除、design 阶段 IM 兜底 |
| `test-session-pointer.sh` | #23 按会话区分的任务指针：同目录两个会话互不串扰、回落顺序、多任务会话的告警措辞；从未 arm 的会话在任何 hook、watchdog、IM 上都安静，以及按本会话自己的修改给出的「未启用」提示 |
| `test-notify-hook.sh` | IM 通知器：注册项、事件映射、配置门、冷却、`include_message` |
| `test-unharvested-role.sh` | 「终态但未收割」检测（L4 主层 + L3 备份）及其 epoch 守卫，含变异清单 |
| `test-session-silence.sh` | 0.32.0 的底线：活动记录、会话静默的触发与每一种压制、StopFailure 记录与一次性报告、对话框归属语义、IM 策略（提问延迟发送、`user --watch`、升级、会话名称）、24 小时静默上限，以及 11-19、11-17 两次事故形态的回放 |
| `test-watchdog-hooks.sh` | hook 布局与语法、`hooks.json`/`monitors.json` 注册项、各 hook 行为烟测、L5 的应拦/应放行措辞矩阵（含否决与计数上限族）、三份清单版本一致 |
| `test-rename-and-conventions.sh` | 命名与目录约定：不留旧名残留、slash command 别名正文等价、long-running-state 约束块在各角色文件就位 |
| `test-release-0-5-0.sh` | 发布门禁：三份清单版本一致、打包产物内容、tag 内容 |
| `test-clean-tmp-skill.sh` | clean-tmp skill 的静态与烟测、文档接线 |
| `test-codex-adaptation.sh` | Codex manifest、runtime adapter 与 hook 根目录契约；默认本地验证不消耗配额，`--real` 会重装 candidate 并启动真实 Codex smoke（消耗配额） |
| `test-cross-review.sh` | 跨 harness 交叉评审脚本：用 PATH 上的假 `codex`/`claude` 验证宿主识别与「只起其它 harness」、只读参数、`ZYZ_*` 清空与 hook 关闭、MCP 隔离及 Codex 插件型 server 的回退、报告捕获、状态分类（ok/empty/failed/timeout/none/skipped）、impl 增量轮跳过与 `ZYZ_CROSS_REVIEW_FORCE`、工作树指纹（排除 `.zyz-worker/` 与任务目录）；不消耗配额 |
| `test-review-round.sh` | 分档改造的评审账本与闸门：`review-round.sh` 的 open / start（含 `--full`）/ result / grant / check / close / tier / status，每档上限、标准档第 2 轮不收敛的提前停、`result` 的 `--rejected` / `--induced` / `--pending`、设计文档快照与修订量、严格档收口检查窗口、escalate 之后要 `grant`、关闭与重开、评审点级升档、改档（升降）都要 `--by user`；`review-gate.sh` 的标记与 `Tier:` 行核对、角色过滤、关闭开关与旧任务 fail open；L5 对增量轮的放行；含变异记录 |
| `test-e2e-layered.sh` | 真 claude 端到端验收（**消耗 API 配额**，需 tmux/git/claude 就位），验证 spawn → L2 起真 claude → 父 shell 不变量 → exactly-once 幂等 → dispatch-bound 绑定 |

一个重要惯例：**被脚本解析或输出的文档串由测试钉住**——SKILL.md 的阶段枚举、README 的目录树条目、模板里 hook 解析的小节和字段。0.34.0 起提示词测试只守四样（[design/execute-task-tiers-design.md](design/execute-task-tiers-design.md) §12.8）：脚本解析或输出的字面量、`## 范围` 一节四处逐字相同、体积上限、每条保留规则一个短锚点；措辞锚点随被删除的文字一起删除，不改写成新措辞的锚点。

## 八、扩展时要成对改的地方

多轮迭代反复踩到的耦合点，改动时必须同步：

- **新增 phase 或改 `SKILL.md` `## 工作流` 的编号**：execute-task SKILL.md 的枚举、`references/orchestration-mode.md` 的阶段映射表（按 §1–§4 定位）、orchestration 的 `worker-status.md` 模板、两边的 SKILL/主控提示词。
- **改 `dispatch.md` 字段**：模板、spawn 与 reuse 两个 Phase-1 写入点、check 的 Phase-2 回写（必须原样保留复用字段与编号仓字段组，否则首次轮询就会丢）、merge/cleanup/reuse 的仓集读取、崩溃恢复章节、T8 测试。
- **改 L2 的 `intent` 枚举**：`agents/` 与 `subagents/` 两份驱动定义（`## 输入` 行 + 各 `## intent=…` 小节）、`templates/monitor.md` 模板的 `driver-intent`、L1 的每个派发点、对应测试。
- **改角色提示词**：`agents/<role>.md` 与 `subagents/<role>.md` 必须同改（正文被逐字节比对）。
- **改「用户设计主导」口径**（§3.3 a2）：`SKILL.md` 的 `## 用户设计主导权` 与 `## 工作流` §2 的批准闸门、`prompts/main-agent.md` 的 `## 设计` 与 `### 实现中发现偏离` 决策表（这张表只写在这里）、`templates/decisions.md`、三个角色提示词两份镜像的 `## 设计与决定`（review-agent 是 `## 任务` 与 `## 等级`）。
- **改设计文档的小节**（`## 快速审阅`、`## 场景`、`## 发生时再查`、`## 关键机制`、`## 拆分` 等）：`templates/design-doc.md`、`skills/execute-task/references/design-doc-discipline.md`、`SKILL.md` `## 工作流` §2 与 §3、`prompts/main-agent.md` 的 `## 设计`（批准前按正文重写快速审阅）与 `## 评审`（派发里指明 `## 场景` 的位置）、三个角色提示词两份镜像（评审者逐条走 `## 场景`，实现者每条场景有测试）、`templates/review-report.md` 的 `## 场景走查`、`templates/change-note.md`（快速档用「怎么验证」充当场景清单）。
- **改范围规则**（§3.3 i）：`docs/design/execute-task-tiers-design.md` §12.3 的代码块是原文；`SKILL.md` 和三个角色提示词两份镜像的 `## 范围` 一节与它逐字相同（测试比较字节），其它文件只引用；`references/review-closure.md` §3 的等级表和 review-agent 的 `## 等级`、`templates/residual-risks.md` 的三节、`templates/review-report.md` 的 `## 改动之外的缺口` 随之对齐。
- **改跨 harness 交叉评审**（§3.3 d2）：`scripts/cross-review.sh`、`skills/execute-task/templates/cross-review-prompt.md`、`SKILL.md` 的 `## 跨 harness 交叉评审` 与 `references/cross-harness.md`、`hooks/scripts/review_round.py` 的 `cross-harness=` 判定、`prompts/main-agent.md` `## 评审` 第 3 步、`templates/task-status.md` `## 发现台账` 的 `跨 harness 运行` 行、`templates/final-report.md` 与 `templates/review-report.md` 的 `评审者:` 字段、以及 `test-cross-review.sh`。新增一种 harness 时改脚本的 `KNOWN_HARNESSES`、`build_cmd` 与该 harness 的只读/隔离参数。
- **改档位或评审轮次规则**（§3.3 h）：`docs/design/execute-task-tiers-design.md` §10、§11、§12（契约）、`hooks/scripts/review_round.py`（上限表、mode、cross-harness、闸门判定的唯一实现）与 `review-round.sh` / `review-gate.sh`、`lib.sh` 的 L5 增量放行、`SKILL.md` 的 `## 档位` 与 `## 评审收口`、`references/review-closure.md`（节号被 `prompts/main-agent.md`、`references/design-doc-discipline.md`、`references/cross-harness.md` 和 `templates/impl-notes.md` 引用，改动时保持节号指向原来的内容）、`prompts/main-agent.md` `## 开局`、`## 提问` 与 `## 评审`、review-agent 两份镜像的 `## 派发` / `## 任务` / `## 等级`、`templates/cross-review-prompt.md`、`references/orchestration-mode.md`（问答入口）、`templates/task-status.md` 的 `- Tier:` 与 `## 评审收口`、`templates/review-report.md`、`templates/impl-notes.md`、`templates/decisions.md`、`hooks/README.md`、`docs/design/watchdog-design.md` §5，以及 `test-review-round.sh` / `test-cross-review.sh` 和 `test-watchdog-hooks.sh` 的提示词锚点。
- **改 watchdog 阈值/路径**：脚本、`hooks/README.md`、execute-task SKILL.md 的 `## Watchdog 强制层`（细则 `references/watchdog.md`）三处口径要一致；告警、事实来源、声明有增减时，同步 `docs/design/watchdog-design.md` 的 §3 / §5 表格。
- **新增一种正当的安静场景**：先看能不能用一种声明表达（扩展 `expect_state.py` 的 kind / 参数 + `expect.sh` + 模板 + 文档），不要在 hook 里加针对该场景的硬编码豁免（`docs/design/watchdog-design.md` §2）。
- **改 fixed-pack 运行时状态格式**（§4.4，`runtime_state.py`）：pack 记录 schema / 槽位布局 / 校验字段一旦变，必须同步 `runtime_native.py`（同一契约的加速实现，正文行为须一致）、observer 投影、以及 `test-watchdog-hooks.sh` 的 T45–T52 崩溃恢复门禁（新增持久化屏障要配套的注入行 + 不变量断言）。新增在终态 cell 里持久化的整数字段时注意 event_receipts 校验器是**精确集合相等 + 逐字段格式校验**：整数字段要进 allow-list 且排除在 hex/token 格式循环之外。

**已知的复制粘贴面。** helper 之间没有共享库（刻意的：每个脚本要能被单独调用、单独读懂），代价是几个小函数在多个脚本里各存一份——`fm_field`（frontmatter 取值，6 份）与 tilde 展开（9 处内联）。这些副本**必须保持行为一致**：`fm_field` 曾出现过分歧（一部分副本缺少「文件不存在则返回空」的守卫，在 `set -e` 下会直接杀掉调用者），已统一。改其中任一份时，同步改全部。

两个刻意保留的命名反直觉之处，不要「顺手统一」：L2 的 agent 叫 driver 但它写的文件仍叫 `monitor.md`（避免测试/模板路径大规模改动）；L1→L2 的输入字段叫 `intent`，落盘的 frontmatter 键叫 `driver-intent`（两名分立是有意的）。

#!/usr/bin/env node
// DevManager MCP 桥：把 DevManager 的本地控制接口(127.0.0.1:39125)包成 MCP 工具。
// AI 工具通过 stdio 连上，就能列/启/停/重启项目、看日志、按分组或启动组合批量启停、处理端口冲突。
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";

const BASE = process.env.DEVMANAGER_URL || "http://127.0.0.1:39125";

async function api(path, { method = "GET", body } = {}) {
  let out;
  try {
    const res = await fetch(BASE + path, {
      method,
      headers: body ? { "Content-Type": "application/json" } : undefined,
      body: body ? JSON.stringify(body) : undefined,
    });
    out = await res.json();
  } catch (e) {
    return { error: `DevManager 未运行或接口不可达 (${BASE})：${e.message}` };
  }
  // 桥是 npx @latest 拉的、app 是用户手动升的，两边版本会脱节。旧版 app 没有新路由，
  // 原样抛一句 "unknown route" 只会让人去查工具名，所以在这里翻译成该做什么。
  if (typeof out?.error === "string" && out.error.startsWith("unknown route")) {
    return {
      error: `这个工具需要更新版的 DevManager：当前运行的这台没有 ${path} 这个接口。` +
             `在 DevManager 菜单里检查更新，升级后重试。(原始响应：${out.error})`,
    };
  }
  return out;
}

/// 后端用 {"error": …} 表示失败。必须翻译成 MCP 的 isError，否则调用方会把
/// 一段 "project not found" 当成正常结果继续往下走。
const text = (obj) => {
  const failed = obj != null && !Array.isArray(obj) && typeof obj === "object" && "error" in obj;
  return {
    content: [{ type: "text", text: JSON.stringify(obj, null, 2) }],
    ...(failed ? { isError: true } : {}),
  };
};

/// 项目定位参数：所有按项目操作的工具都用同一组，name 和 id 二选一
const TARGET = {
  name: z.string().optional().describe("项目名，如 ark-us-vue/dev"),
  id: z.string().optional().describe("项目 id（与 name 二选一）"),
};

const server = new McpServer({ name: "devmanager", version: "0.4.0" });

// ─── 查询 ───────────────────────────────────────────────

server.tool(
  "list_projects",
  "列出 dev 项目及其运行状态(state / port / ready / cpu / mem_mb / uptime_sec / tags)。项目多时用 tag / state / q 先筛。",
  {
    tag: z.string().optional().describe("只看某个分组"),
    state: z.enum(["running", "starting", "stopped"]).optional().describe("只看某种状态"),
    q: z.string().optional().describe("按项目名或路径模糊匹配"),
  },
  async (args) => {
    const q = new URLSearchParams(Object.entries(args).filter(([, v]) => v != null));
    return text(await api(`/projects${q.toString() ? `?${q}` : ""}`));
  }
);

server.tool(
  "list_tags",
  "列出所有分组(tag)及每组的项目数 / 运行中数量 / 项目名。要整组启停时先用它确认组名。",
  {},
  async () => text(await api("/tags"))
);

server.tool(
  "health",
  "DevManager 总体健康状态:运行中数量 / 总项目数 / 版本。(各项目的 cpu / mem_mb / uptime_sec / ready 见 list_projects)",
  {},
  async () => text(await api("/health"))
);

server.tool(
  "get_logs",
  "取某个项目的日志(纯文本，已去 ANSI)。传 since=上次返回的 cursor 只取其后新增行(流式 tail 用),否则取最后 lines 行。返回里带 cursor 供下次续读。",
  {
    ...TARGET,
    lines: z.number().optional().describe("行数，默认 200(不传 since 时生效)"),
    since: z.number().optional().describe("上次返回的 cursor，只取其之后的新增行"),
  },
  async ({ name, id, lines, since }) => {
    const q = new URLSearchParams();
    if (id) q.set("id", id);
    else if (name) q.set("name", name);
    if (since != null) q.set("since", String(since));
    else if (lines) q.set("lines", String(lines));
    return text(await api(`/logs?${q}`));
  }
);

server.tool(
  "get_merged_logs",
  "取所有项目交织在一起的合并日志流(每行带项目名)，就是界面「日志」页看的那条。排查「A 挂了是不是因为 B 先崩」这类跨项目问题时比逐个 get_logs 好用。同样支持 since 游标续读。",
  {
    lines: z.number().optional().describe("行数，默认 200(不传 since 时生效)"),
    since: z.number().optional().describe("上次返回的 cursor，只取其之后的新增行"),
  },
  async ({ lines, since }) => {
    const q = new URLSearchParams();
    if (since != null) q.set("since", String(since));
    else if (lines) q.set("lines", String(lines));
    return text(await api(`/merged_logs${q.toString() ? `?${q}` : ""}`));
  }
);

server.tool(
  "list_ports",
  "列出本机所有正在监听的 TCP 端口及占用进程(port / command / pid / addr)。managed=true 表示该端口是 DevManager 启动的项目占的。",
  {},
  async () => text(await api("/ports"))
);

// ─── 单个项目的启停 ──────────────────────────────────────

server.tool(
  "start_project",
  "启动一个 dev 项目。端口已被占用时不会闷头启动，而是返回 error=port_in_use 和 conflict 详情(占用者是我们的项目还是外部进程)；确认要抢端口就带 force=true 重试，会先停掉占用者再启动。启动是异步的，要等到真能访问请接着调 wait_ready。",
  {
    ...TARGET,
    force: z.boolean().optional().describe("端口被占时先停掉占用者再启动，默认 false"),
  },
  async (args) => text(await api("/start", { method: "POST", body: args }))
);

server.tool(
  "stop_project",
  "按项目名或 id 停止一个 dev 项目。",
  TARGET,
  async (args) => text(await api("/stop", { method: "POST", body: args }))
);

server.tool(
  "restart_project",
  "按项目名或 id 重启一个 dev 项目。",
  TARGET,
  async (args) => text(await api("/restart", { method: "POST", body: args }))
);

server.tool(
  "wait_ready",
  "等一个项目真正起来，再返回。outcome: ready=声明的端口已通(或探到了监听端口)；running=没声明端口也没探到，只知道进程还活着；stopped=进程已经退了(多半是启动失败，去看 get_logs)；timeout=到点还没通。",
  {
    ...TARGET,
    timeout: z.number().optional().describe("最多等几秒，默认 60，上限 300"),
  },
  async (args) => text(await api("/wait_ready", { method: "POST", body: args }))
);

server.tool(
  "clear_logs",
  "清空某个项目已累积的日志(内存里的和落盘的都清)。常用于「清干净再重启，好看清这一次的输出」。",
  TARGET,
  async (args) => text(await api("/clear_logs", { method: "POST", body: args }))
);

// ─── 批量启停 ───────────────────────────────────────────

server.tool(
  "start_tag",
  "启动一个分组里所有还停着的项目(同时起，不编排顺序)。要「先后端再前端」这种顺序请用启动组合 start_profile。",
  { tag: z.string().describe("分组名，见 list_tags") },
  async (args) => text(await api("/start_tag", { method: "POST", body: args }))
);

server.tool(
  "stop_tag",
  "停掉一个分组里所有在跑的项目。",
  { tag: z.string().describe("分组名，见 list_tags") },
  async (args) => text(await api("/stop_tag", { method: "POST", body: args }))
);

server.tool(
  "stop_all",
  "停掉当前所有在跑的项目。",
  {},
  async () => text(await api("/stop_all", { method: "POST" }))
);

server.tool(
  "list_profiles",
  "列出所有启动组合(profiles)、组内项目及各自在跑的数量。",
  {},
  async () => text(await api("/profiles"))
);

server.tool(
  "create_profile",
  "新建一个启动组合。projects 数组的顺序就是启动顺序，按「先后端、再网关、最后前端」这样排。里面有认不出的项目名会整个报错，不会建一半。",
  {
    name: z.string().describe("组合名，不能和已有组合重名"),
    projects: z.array(z.string()).describe("项目名或 id，按启动先后排列"),
  },
  async (args) => text(await api("/create_profile", { method: "POST", body: args }))
);

server.tool(
  "update_profile",
  "改一个已有组合：改名用 new_name，调整成员或顺序用 projects(整体替换，不传就不动)。",
  {
    name: z.string().optional().describe("按组合名定位"),
    id: z.string().optional().describe("按组合 id 定位"),
    new_name: z.string().optional().describe("改成这个名字"),
    projects: z.array(z.string()).optional().describe("新的成员列表，顺序即启动顺序"),
  },
  async (args) => text(await api("/update_profile", { method: "POST", body: args }))
);

server.tool(
  "delete_profile",
  "删除一个启动组合(组里的项目本身不受影响)。",
  {
    name: z.string().optional().describe("组合名"),
    id: z.string().optional().describe("组合 id（与 name 二选一）"),
  },
  async (args) => text(await api("/delete_profile", { method: "POST", body: args }))
);

server.tool(
  "start_profile",
  "按名字或 id 启动一个启动组合：按组合里存的顺序逐个启动，起一个等它真就绪再起下一个(单个 40s 超时兜底)。适合「先起后端、等它通了再起前端」。接口立刻返回，整组起完要花一会儿。",
  {
    name: z.string().optional().describe("组合名"),
    id: z.string().optional().describe("组合 id（与 name 二选一）"),
  },
  async (args) => text(await api("/start_profile", { method: "POST", body: args }))
);

server.tool(
  "stop_profile",
  "停掉一个启动组合里所有在跑的项目。",
  {
    name: z.string().optional().describe("组合名"),
    id: z.string().optional().describe("组合 id（与 name 二选一）"),
  },
  async (args) => text(await api("/stop_profile", { method: "POST", body: args }))
);

// ─── 端口 ──────────────────────────────────────────────

server.tool(
  "kill_port",
  "释放一个被占用的端口。占用者是 DevManager 管的项目就走正常停止流程；是外部进程则向它发 SIGTERM。这会结束一个正在运行的进程，用之前先用 list_ports 看清占用者是谁。端口本来就空闲时什么都不做。",
  { port: z.number().describe("要释放的端口，如 5173") },
  async (args) => text(await api("/kill_port", { method: "POST", body: args }))
);

// ─── 项目增删改 ─────────────────────────────────────────

server.tool(
  "create_project",
  "创建一个新 dev 项目并加入 DevManager(可选自动启动)。name 不填会用 文件夹名/命令 自动生成。",
  {
    path: z.string().describe("项目目录，如 ~/my-app"),
    command: z.string().describe("启动命令，如 npm run dev"),
    name: z.string().optional().describe("项目名，不填自动生成"),
    port: z.number().optional().describe("端口，用于就绪探测/开浏览器"),
    tags: z.array(z.string()).optional().describe("标签(分类)"),
    note: z.string().optional().describe("项目描述/备注"),
    start: z.boolean().optional().describe("创建后是否立即启动"),
  },
  async (args) => text(await api("/create", { method: "POST", body: args }))
);

server.tool(
  "update_project",
  "按项目名或 id 更新已有项目的字段(只改传入的字段)。常用于设置描述 note。注意 name 同时是定位条件和可改字段，所以改名必须用 id 定位。",
  {
    name: z.string().optional().describe("按项目名定位；用 id 定位时则是要改成的新名字"),
    id: z.string().optional().describe("按 id 定位"),
    note: z.string().optional().describe("项目描述/备注"),
    command: z.string().optional().describe("启动命令"),
    path: z.string().optional().describe("项目目录"),
    port: z.number().optional().describe("端口"),
    tags: z.array(z.string()).optional().describe("标签(分类)"),
  },
  async (args) => text(await api("/update", { method: "POST", body: args }))
);

server.tool(
  "delete_project",
  "按项目名或 id 删除一个项目(磁盘上的代码不动)。",
  TARGET,
  async (args) => text(await api("/delete", { method: "POST", body: args }))
);

const transport = new StdioServerTransport();
await server.connect(transport);

import type { Metadata } from "next";
import { DocsShell } from "../components/docs-shell";
import { DocLink } from "../components/doc-link";
import { Cmd, InlineCode } from "../components/code-block";
import { Prose, Section } from "../components/section";

export const metadata: Metadata = {
  title: "Agent status",
  description:
    "How Spaces knows whether Claude Code, Codex, opencode, GitHub Copilot CLI, or pi is working, waiting for you, or done.",
};

export default function CodingAgentsDocsPage() {
  return (
    <DocsShell
      title="Agent status"
      description="Spaces tracks a coding agent's state in your sidebar, so you always know which one needs you next."
      pagePath="/docs/coding-agents"
    >
      <Section id="supported-agents" title="Supported agents">
        <Prose>
          Spaces tracks Claude Code, Codex, opencode, GitHub Copilot CLI, pi (1.1.0 or later), and Amp. Start any of them in a
          Spaces terminal and it shows up as its own row, listed under Coding Agents in that
          terminal&apos;s workspace.
        </Prose>
      </Section>

      <Section id="hooks" title="Status hooks">
        <Prose>
          Spaces reports agent state through a small hook it installs into each agent&apos;s own
          configuration. Spaces offers to install these the first time it detects an agent, in the
          skippable coding-agents step at first launch, and any time after that from{" "}
          <strong>Settings &rarr; Coding Agents</strong>. It touches{" "}
          <InlineCode>~/.claude/settings.json</InlineCode> for Claude Code,{" "}
          <InlineCode>~/.codex/hooks.json</InlineCode> for Codex (which also turns on Codex&apos;s hooks
          feature), and a plugin file under{" "}
          <InlineCode>~/.config/opencode/plugin/</InlineCode> for opencode. For Copilot it writes
          its own file, <InlineCode>~/.copilot/hooks/spaces.json</InlineCode>, and leaves your other
          Copilot hook files alone. For pi it writes its own extension,{" "}
          <InlineCode>~/.pi/agent/extensions/spaces.ts</InlineCode>, and leaves your other pi
          extensions alone. For Amp it writes its own plugin,{" "}
          <InlineCode>~/.config/amp/plugins/spaces.ts</InlineCode>, and leaves your other Amp
          plugins alone.
        </Prose>
        <Prose>
          Settings &rarr; Coding Agents shows, per agent, one of five states: not installed, out of
          date, switched off in the agent, not yet trusted in Codex, or installed. A row shows a button
          only when there is something to do: <strong>Install</strong>, <strong>Update</strong>, or, for
          Codex hooks waiting for trust, <strong>Trust in Codex</strong>. Hooks switched off in the
          agent are turned back on in the agent itself; for Copilot that means the{" "}
          <InlineCode>disableAllHooks</InlineCode> setting in{" "}
          <InlineCode>~/.copilot/settings.json</InlineCode> (<InlineCode>copilot config disableAllHooks false</InlineCode>),
          and for pi it means checking <InlineCode>spaces.ts</InlineCode> again in <InlineCode>pi config</InlineCode>.
        </Prose>
        <Prose>
          Copilot reports nothing until you send its first prompt, so a Copilot you just launched shows
          as a row once Spaces sees it running, and its status follows from the first prompt on. Copilot
          shows as blocked only while a permission prompt or a question from the agent is waiting for
          you. Pressing Esc on a permission prompt ends the turn without a hook, so that row stays
          blocked until your next prompt.
        </Prose>
        <Prose>
          pi has no permission prompts, so a pi row shows as blocked only while a dialog opened by one
          of your pi extensions (a confirmation, a choice, or an input) is waiting for you during a
          turn. pi&apos;s own startup trust prompt and its <InlineCode>/login</InlineCode> picker
          don&apos;t show as blocked. A pi row shows done when the turn has fully settled, after any
          retries, and it follows the conversation when you start another with{" "}
          <InlineCode>/new</InlineCode> or resume one. pi older than 1.1.0 isn&apos;t tracked, and
          Spaces reports only from pi&apos;s interactive terminal, not from{" "}
          <InlineCode>pi -p</InlineCode> or the json and rpc modes.
        </Prose>
        <Prose>
          Amp reports from your first prompt on: a freshly launched Amp shows as a row once Spaces
          sees it running, and its status follows once you send a prompt. An Amp row follows the thread
          you are looking at, so starting a new thread or continuing another keeps it in step. Amp asks
          for no tool approvals by default, so an Amp row shows as blocked only when a tool approval is
          waiting; a question from the agent or a dialog from one of your Amp plugins does not show as
          blocked. Spaces does not report from Amp&apos;s execute mode (<InlineCode>amp -x</InlineCode>).
          Removing <InlineCode>spaces.ts</InlineCode> from the plugins folder is how you switch the
          integration off.
        </Prose>
        <Prose>
          Copilot asks whether you trust a folder each time you start it in one it has not
          remembered, and runs nothing until you answer. The first time it asks in a project, choose{" "}
          <strong>Yes, and remember this folder</strong>, or trust <InlineCode>~/spaces</InlineCode>{" "}
          (where Spaces keeps its workspaces) and your project folders in Copilot; trusting a folder
          covers the folders under it. Otherwise an agent Spaces spawns or an automation answers the
          question with its prompt and does nothing, so trust the folders first and spawned agents and
          automations can start without a person at the keyboard.
        </Prose>
        <Prose>
          Codex runs no hook until you trust it. <strong>Trust in Codex</strong> first lists the exact
          commands Codex will run, then records the trust through Codex for those Spaces hooks only.
          Hooks from other tools, and hooks you switched off in Codex, stay as they are. Codex sessions
          already running pick up the hooks when they restart. If Codex can&apos;t record the trust,
          the row shows Codex&apos;s reason: update Codex, or open it in a terminal and trust the hooks
          there. Installing again keeps the trust as long as the hooks come out the same; a Spaces update
          that changes them asks for trust again, and hooks you switched off in Codex stay off through
          it.
        </Prose>
        <Prose>
          A hook or an MCP call counts for a terminal only when it comes from a process running inside
          that terminal. A process carried out of its terminal still carries that terminal&apos;s
          identity, so Spaces ignores it rather than show its status on the wrong row. Agents running
          inside tmux or screen therefore don&apos;t report status to Spaces.
        </Prose>
        <Prose>
          Agents that report their own status to the terminal (Claude Code and Codex do, through the
          terminal Program Status Protocol) take over the working, blocked, and done states of their
          row from the hooks, and raise the same alerts. Hooks still provide the conversation Spaces
          resumes, the brief, and when the agent starts and exits. This needs no setup, and it applies
          only to terminals where Spaces has identified a coding agent.
        </Prose>
      </Section>

      <Section id="codex-server" title="Codex's background server">
        <Prose>
          Codex 0.157 and later can run its sessions on one shared background server, started by the
          first Codex you open. Every session on that server runs with the first terminal&apos;s
          environment, so Spaces can&apos;t tell which terminal it belongs to. In Spaces terminals,
          Spaces starts Codex with <InlineCode>--no-daemon</InlineCode>, so each session runs in its own
          process with its own terminal&apos;s environment and reports to its own row.{" "}
          <InlineCode>which codex</InlineCode> shows a small Spaces wrapper that runs your own Codex
          with that flag. <InlineCode>codex agents</InlineCode>, <InlineCode>codex queue</InlineCode>,
          and <InlineCode>--remote</InlineCode> run exactly as you typed them. This needs Codex 0.156
          or later: an older Codex stops with &quot;unexpected argument &apos;--no-daemon&apos;&quot;
          in Spaces terminals until you update it.
        </Prose>
        <Prose>
          A Codex session started some other way can still land on the background server, and Spaces
          ignores its hooks. While that server is running, the Codex row in Settings &rarr; Coding Agents
          says so and offers <strong>Stop Server</strong>. Stopping ends the Codex sessions running on
          it. Their conversations are kept, and you can resume them in a Spaces terminal.
        </Prose>
        <Prose>
          Spaces keeps its wrapper first on <InlineCode>PATH</InlineCode> in zsh, bash, and fish, even
          when your startup files add their own folders. The exception is macOS&apos;s built-in{" "}
          <InlineCode>/bin/bash</InlineCode>, which doesn&apos;t load Spaces&apos; startup file: if your
          bash startup files put another <InlineCode>codex</InlineCode> ahead of the wrapper, that Codex
          can still use the background server.
        </Prose>
      </Section>

      <Section id="states" title="States">
        <ul className="mt-3 space-y-2 text-sm leading-7 text-foreground-soft">
          <li>• <strong>Working</strong> (green): the agent is running a turn.</li>
          <li>
            • <strong>Blocked</strong> (amber): the agent is waiting on a permission prompt or your
            answer. Counts toward Alerts and the Dock badge until it clears on its own.
          </li>
          <li>
            • <strong>Done</strong> (blue): the agent finished a turn. Stays in Alerts and the Dock
            badge until you dismiss it or{" "}
            <DocLink href="/docs/alerts#visiting">visit its terminal</DocLink>.
          </li>
          <li>
            • <strong>Idle</strong> (gray): not doing anything at the moment, whether it is sitting at
            its prompt or has not started a turn yet.
          </li>
        </ul>
        <Prose>
          When the agent&apos;s process exits, its row reads &quot;Exited&quot; while the terminal stays
          open, and disappears once its terminal session ends; closing its pane only detaches the
          terminal and leaves the exited row in place. An agent that asks a question in plain
          text, without going through a permission prompt, shows as done rather than blocked, since
          Spaces has no hook for a plain-text question.
        </Prose>
        <Prose>
          Status shows on the sidebar row, in <DocLink href="/docs/alerts">Alerts</DocLink>, in the
          command palette, in the All agents cycling mode, and on the iPhone Agents tab.
        </Prose>
      </Section>

      <Section id="briefs" title="Agent briefs">
        <Prose>
          A coding agent can keep one short brief: a status page it writes about itself, covering what
          it is doing, when a long step should finish, questions for you, and its task list. Spaces
          shows it read-only beside the agent&apos;s terminal, and it is the agent&apos;s own writing,
          never something Spaces adds for it. Any terminal where Spaces has detected a supported coding
          agent can keep one.
        </Prose>
        <Prose>
          A brief belongs to the agent&apos;s conversation. Resume that conversation later in the same
          workspace, by hand or through{" "}
          <DocLink href="/docs/restarts#restore">Bringing agents back</DocLink>, and the brief comes
          back with it; a resumed Codex shows it after your first prompt. A new conversation in the same
          terminal, such as after <InlineCode>/clear</InlineCode>, starts without one. A brief is deleted
          when the agent clears it or when you delete its workspace.
        </Prose>
        <Prose>
          On the Mac it renders as a column at the trailing edge of the agent&apos;s pane. Show or hide
          it with <InlineCode>⌥⌘B</InlineCode> (configurable in Settings → Shortcuts), the footer&apos;s brief glyph, the pane&apos;s
          &quot;&#8943;&quot; menu (&quot;Hide Brief&quot; or &quot;Show Brief&quot;), or a global panel
          window&apos;s title strip. On iPhone and iPad, a brief button in the terminal&apos;s top bar
          opens a sheet, which also opens on its own for an agent whose brief you have not dismissed.
          The sidebar and the iPhone agent rows show a small glyph when the agent has a brief.
        </Prose>
        <Prose>
          A brief&apos;s first line is its one-line summary, shown wherever there is no room for the
          whole document: <Cmd>spaces agent list</Cmd>, <Cmd>spaces agent status</Cmd>, and subscribe
          notifications. For the commands that read and write a brief, see{" "}
          <DocLink href="/docs/orchestration#brief">briefs</DocLink>. For your own notes on a workspace,
          see <DocLink href="/docs/workspaces#notes">workspace notes</DocLink>.
        </Prose>
      </Section>

      <Section id="pinned-threads" title="Pinned threads">
        <Prose>
          Pin a conversation you keep coming back to. Right-click an agent in the sidebar (long-press
          on iPhone), choose Pin, and give it a name. The pinned thread stays at the top of its
          workspace&apos;s agents under that name, even after the agent stops.
        </Prose>
        <Prose>
          Click a pinned thread that is not running and Spaces resumes that conversation in a new
          terminal. A pin stays on the conversation you pinned: if you run{" "}
          <InlineCode>/clear</InlineCode> in it, the terminal carries on as an ordinary agent and the
          pin stays behind, ready to resume. Pin is unavailable until the agent has a conversation it
          can resume, and for one-shot runs such as <InlineCode>claude -p</InlineCode>. Unpin keeps a
          running agent under its name and removes a stopped one from the list. On iPhone, the Agents
          tab gathers every pinned thread in a Pinned group.
        </Prose>
      </Section>

      <Section id="usage" title="Weekly limit">
        <Prose>
          Spaces shows how much of each coding agent&apos;s weekly limit is left, and when it resets,
          for Claude Code and Codex on every connected device. On the Mac, the Usage row in the sidebar
          opens the Usage pane. On iPhone, the top of the Agents
          tab lists each one under &quot;Weekly limit left&quot;. Only the weekly limit is shown.
        </Prose>
        <Prose>
          Each line also says when the limit resets and, when you are on pace to use it up first, an
          estimate of when it runs out (&quot;runs out ~Thu 3:00 PM&quot;), based on how much you have
          used so far this week. A thin tick on each bar marks where the limit would be if you used it
          evenly across the week, so a bar that reaches past the tick will last until the reset. Codex is read live. Claude Code reports its limit only after a reply, so its line says when
          the reading was taken (&quot;as of 2:14 PM&quot;), and an account you have not used lately shows
          its last reading. Each line is one account, named by its email with its plan underneath. An
          account used on several devices shows once.
        </Prose>
        <Prose>
          Claude Code readings come from a status line Spaces adds when it installs Claude Code&apos;s
          hooks. Your own status line keeps working and shows exactly what it did before. If you
          installed the hooks before Spaces showed usage, the Claude Code row in Settings → Coding Agents
          offers Update; run it once and send a message. A project&apos;s own{" "}
          <InlineCode>statusLine</InlineCode> setting overrides Spaces&apos;, and running{" "}
          <InlineCode>/statusline</InlineCode> in Claude Code replaces it until you update the hooks
          again. Codex run with a custom <InlineCode>CODEX_HOME</InlineCode> is not read.
        </Prose>
      </Section>

      <Section id="stopping" title="Stopping an agent">
        <Prose>
          End an agent and its terminal from its sidebar row, from the iPhone Agents tab, or with{" "}
          <Cmd>spaces agent kill</Cmd>.
        </Prose>
      </Section>

      <Section title="Driving several agents">
        <Prose>
          Once agents report their state, one agent, or you from a single terminal, can watch and drive
          the others across your workspaces and devices. See{" "}
          <DocLink href="/docs/orchestration">Orchestrate agents</DocLink>.
        </Prose>
      </Section>

      <Section title="See also">
        <ul className="mt-3 space-y-2 text-sm leading-7 text-foreground-soft">
          <li>
            • <DocLink href="/docs/orchestration">Orchestrate agents</DocLink>, for spawning, watching,
            and stopping agents from another agent.
          </li>
          <li>
            • <DocLink href="/docs/automations">Automations</DocLink>, for running an agent on a
            schedule.
          </li>
          <li>
            • <DocLink href="/docs/cli#agents">CLI</DocLink>, for every <Cmd>spaces agent</Cmd> command.
          </li>
        </ul>
      </Section>
    </DocsShell>
  );
}

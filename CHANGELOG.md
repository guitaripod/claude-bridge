# Changelog

Each release in a line or two per change, written for the person deciding whether to update. The
app reads this file from the project's head, so what it shows as new is exactly what is listed
here above the version a machine is running.

## 1.52.3 — 2026-12-05

- A machine that has the Codex CLI now says so. Codex speaks to this server through an adapter, and only the adapter was looked for, so a machine where `codex` was installed and signed in listed no Codex at all and a first run on a machine with nothing else ended at "no coding agent yet". `codex` on the PATH now lists Codex as found, the app offers it like any agent it finds, and it runs through the adapter that `npx` fetches.

## 1.52.2 — 2026-12-05

- A chat with opencode or Oh My Pi is listed with the model and the thinking level it runs on. Until now every such chat that nobody had opened through this server was listed as running on "default", so a list of hundreds of chats named no model at all. opencode's chats are read from its own record of its sessions, Oh My Pi's from the transcripts it writes, and a chat with any other agent keeps the model it was opened on.

## 1.52.1 — 2026-12-05

- `~/.claude-bridge/bin/claude-bridge` keeps working on a machine that moved to tailscode-server: the old program name stays as a link to the new one, so `~/.claude-bridge/bin/claude-bridge pair`, the line the installer used to print for showing the code again, still shows it. 1.52.0 took the old name away; a machine it already moved gets the link back the first time 1.52.1 starts.

## 1.52.0 — 2026-12-05

- claude-bridge is now tailscode-server. It hosts Claude Code, opencode, Oh My Pi and every other agent for Tailscode, so it carries the app's name. A machine that updates moves itself the first time it starts: the folder becomes `~/.tailscode-server`, the program `tailscode-server`, and the service `tailscode-server.service` on Linux or `com.guitaripod.tailscode-server` on a Mac. Your chats, settings, password and address stay as they are, and `~/.claude-bridge` stays as a link, so a path you wrote down keeps working. If the server does not come up under its new name, everything is put back as it was and the next update tries again. Drop-ins you added beside the systemd unit move with it, a service you wrote yourself is left alone, and the settings keep their `BRIDGE_` names. Anything of yours that names the service (`systemctl --user restart claude-bridge`) needs the new name.
- On a Mac, macOS asks once more for the privacy permissions it had given the old name (Documents, Desktop, Full Disk Access), because the program has a new place. Answer on the Mac the next time an agent reaches into one of those folders.
- The install command is now `curl -fsSL https://raw.githubusercontent.com/guitaripod/tailscode-server/master/install.sh | bash`. The old address keeps working.

## 1.51.0 — 2026-12-05

- One server is left running on a machine that moved here. Once Tailscode has moved opencode's or Oh My Pi's chats onto this bridge, it asks the bridge to turn the agent's old server off, and the bridge stops `opencode serve` or omp-bridge and keeps it from starting again. A server in the middle of a turn is not cut off: the bridge asks it first, leaves it up while it is busy, and turns it off by itself as soon as the turn is over, across a restart of its own too. Nothing is deleted: the service files, the settings and omp-bridge's state stay, and enabling the service again brings it back. An opencode service nothing says was set up for Tailscode is left alone, and the bridge refuses while it does not host the agent itself.
- A second phone or computer gets in without a trip to the machine. Where this bridge wants a password a device does not hold, the device can prove itself with the password it already holds for the old server on that machine, and is given the bridge's. A wrong password is refused, and five wrong tries close that door for ten minutes.

## 1.50.0 — 2026-12-04

- The subagents opencode starts stay inside the chat that started them. opencode keeps every subagent as a session of its own and lists them next to your chats, so two thirds of a busy machine's opencode list was not chats at all. They are off the list now, and the chat that started one shows it as a subagent: what it was asked, whether it is still at work, and its own messages when you open it.
- A new name for an opencode chat reaches opencode. Rename the chat in Tailscode and opencode's own screens show the same name. A name given while a turn runs is written once the turn ends, so it does not race the name opencode gives the chat itself.
- The Live Activity says a chat needs you while opencode or Oh My Pi waits for your leave. Before, the card kept saying the turn was at work while it stood still on a permission card.

## 1.49.0 — 2026-12-04

- An opencode chat can be wound back. Pick one of your own messages and the bridge sets it and everything after it aside and has opencode put the files it changed since back as they were, the way opencode's own undo does. Nothing is lost yet: Restore brings the messages and the files back, and your next message makes it final, at which point opencode forgets what was set aside. A second undo further back replaces the first, a message sent while opencode is still putting files back waits and then starts, and an undo you make final or take back in opencode's own terminal is followed here. It shows in the Tailscode builds that follow this release, on chats with an agent that keeps snapshots (opencode today); a chat with Claude Code or Oh My Pi says nothing of it.

## 1.48.0 — 2026-12-04

- A machine that ran omp-bridge keeps what omp-bridge knew. Add Oh My Pi here and every chat is listed as you left it: under the name it had (the transcripts hold none), with its pin, bookmark, archive and read mark, and the chats you deleted stay gone, which Oh My Pi itself never forgets. What is taken over is kept by this bridge, so removing omp-bridge later changes nothing. A mark made here since wins over an older one from there, and omp-bridge can keep running beside this bridge for a device that still talks to it. `GET /agents/:id/former-ids` answers which conversation each of omp-bridge's own chat ids was.
- A machine without Claude Code is a machine like any other. A chat that names no model starts on the first agent that is ready (opencode, Oh My Pi or any other), `GET /status` says `claudeInstalled: false` and names that agent's model, and the installer no longer asks for Claude Code when another agent is on the computer.
- A session Oh My Pi named itself goes by that name.

## 1.47.0 — 2026-12-04

- A chat with opencode or Oh My Pi shows how full its context is and what it has cost. The agent's own count is kept on the conversation after every turn, and the context reading answers it, so the ring and the cost stop being empty for these chats.
- Compacting an agent's chat shows. `/compact` in an opencode chat, or a compaction the agent starts by itself, now puts up the same "Compacting…" card and leaves the same seam in the conversation as a Claude Code compaction, with the summary opencode wrote.

## 1.46.0 — 2026-12-04

- An agent's question is a question card. When opencode, Oh My Pi or any other agent asks you something in the middle of its work, the chat now shows the same card a Claude Code question gets, the turn stops there, and your phone says a question is waiting. Pick an answer or type one and the agent carries on with the work it was doing. Before, the bridge never told an agent it could ask, so opencode's question tool failed and the agent guessed. This works in the Tailscode you have today.
- opencode asks before it does what your rules say needs asking. A command or an edit that opencode wants leave for is held on a card with allow once, always allow and reject, instead of being let through. It shows in the Tailscode builds that follow this release; in older apps, and for Oh My Pi, which asks before every single command, the bridge keeps giving leave as before so that no turn is left waiting on a card nobody can see.
- Tool cards of an agent's turn show what the tool was given. opencode announces a call before it knows its input, and the card stayed empty: a Write with no path, an Edit with no change. The input is now added as soon as the agent sends it.
- What a subagent says no longer runs into its parent's answer. Its work is the one Agent card in the conversation that started it.
- Plan and build. The ways of working an agent offers are listed with the agent, and a message can move its conversation to one; a mode the agent moves to itself, as opencode does when a plan is approved, is kept. The slash commands an agent takes are listed too (`GET /agents/:id/commands`). Both show in the Tailscode builds that follow this release.
- opencode is spelled the way it spells itself, in lower case.

## 1.45.0 — 2026-12-04

- The bridge can show the chats your other agents already hold. Every conversation you had with opencode or Oh My Pi, in a terminal or in another app, can now appear in the bridge's own list beside your Claude Code chats, under the id its agent gave it, and be opened, continued, forked and deleted from there; a turn you take in the terminal shows up in the app and the other way round, because both carry on the agent's one session. This is the groundwork for Tailscode needing one server on a machine instead of one per agent. Nothing changes for the Tailscode you have today: the bridge shows these chats only to an app that asks for them, and the builds that ask follow this release.
- Oh My Pi can be added as an agent. When `omp` is installed on the machine it is listed under Agents like Hermes or Antigravity, and a chat with it runs through the bridge.
- Reading an Oh My Pi chat never changes it. Its history is read from the transcript Oh My Pi writes, so a chat keeps its real times, models and costs, shows everything said before a compaction, and is dated by when somebody last spoke in it and not by when a program last opened it.
- A chat whose folder has since been deleted can still be continued. Its agent now starts in your home folder instead of failing to start.
- The session an agent is tested with when you add it is deleted again where the agent can, so those tests stop piling up as empty chats in the agent's own list.

## 1.44.0 — 2026-12-04

- A chat you read on one device is read on all of them, opencode chats included. opencode keeps no record of what you have read, so an opencode chat read on your phone showed as unread on your Mac the next time it opened. The bridge on the same machine now keeps that record for its opencode chats too, and every Tailscode asks it. It shows in the Tailscode builds that follow this release; older apps never ask.

## 1.43.2 — 2026-12-03

- A reply you are meant to send on — an email, a message, a post — comes as one fenced block with a copy button, instead of a quote whose `>` marks you strip by hand before it is fit to send.

## 1.43.1 — 2026-11-29

- "Compacting…" no longer stays on screen for the rest of a turn that did not compact. Claude Code now writes a summary in the background and, partway through a turn, can announce it is compacting while it waits for that summary, then carry on without using it. The bridge took that announcement for a compaction and never heard it end, so the card and its clock kept running until the turn finished. The moment Claude Code goes back to work, the compaction is over.

## 1.43.0 — 2026-11-29

- The repository says whose each uncommitted change is. When several chats share one checkout, `GET /git` now names, for every changed file it can, the chat that wrote it and whether that chat is working right now, so Tailscode can show this chat's changes apart from another chat's before anyone commits. It is read from the transcripts on the machine: a chat's file edit of that very file, or the only chat whose shell command named the file while it was being written. A file written by a person, a build or an agent this bridge does not host is reported as not traced rather than guessed. Nothing is written into the repository.
- Finding which chat made a commit answers in a second after a restart instead of ten, and the bridge reads its transcripts' list about fifty times faster on Linux, which every look at what shipped and every repository read now does every few seconds.

## 1.42.1 — 2026-11-29

- A chat can be found by what it shipped: `GET /work` answers every commit this machine's conversations made, each with the conversation that made it, the files it changed, whether a remote has it and the tag it shipped in. Nothing is written into a repository to know this. The bridge reads the commands each conversation ran from the transcripts already on disk and joins them to the commits its repositories hold, by the commit's subject and its time, so it works for history from before this release and for commits made quietly. The first read of a machine's history takes about ten seconds in the background at start; after that an answer takes a few hundredths of a second. It shows in the Tailscode builds that follow this release; older apps never ask.

## 1.41.1 — 2026-11-29

- Stop stops a turn the agent started on its own. When background work finishes, Claude Code carries on by itself, and pressing Stop in that turn used to say it had stopped while the agent kept going. Now it is interrupted like any other turn.

## 1.41.0 — 2026-11-28

- Google Antigravity, from any Tailscode: the machine's Agents list now offers it by name. It uses the `agy` already on the machine when there is one (1.5.0 or newer, the first that speaks ACP; an older copy is passed over), and otherwise adding it downloads Google's CLI from its own releases, checked against the digest published beside it. You sign in from your phone: the machine runs Antigravity's own paste-a-code sign-in, hands you the link and takes the code back. A Gemini API key works as the other way in.
- An Antigravity chat reads like any other: its commands, edits and web searches are drawn as what they are with a command's own output, its checklist of steps is the task board, a question it asks you is a card you answer with a tap (and the chat reads as waiting on you until you do), each model offers the thinking levels it really takes, and a file it names by its path shows in the chat. When its model refuses a request, out of quota or with a key that no longer works, the turn fails with the service's own message instead of ending as an answer. If it turns out to be signed out mid-conversation, the turn says so, the agent reads as needing sign-in, and the conversation picks up where it was once you have signed in.
- Signing in to any agent from another device works where it did not: the machine now tells agents it can run a terminal sign-in (so they offer the kind a phone can finish) and runs it as the agent's own command, which is also what Hermes's setup needed. A sign-in's long link is shown as its site, with the button still opening the whole link.
- An agent download carries on when the device that asked gives up waiting, and asking again waits for the same download. An agent process whose conversation could not be opened is no longer left running, and agents that can pick a conversation back up are kept warm four at a time rather than all for half an hour.

## 1.40.1 — 2026-11-27

- A chat whose turn ended while a background agent it launched kept working no longer reads as running until that agent finishes: the agent's own lines no longer open a turn in the parent, so a message you send goes straight to Claude instead of waiting behind the agent.

## 1.40.0 — 2026-11-27

- A WebM, a Matroska or an Ogg an agent names now plays on an iPhone, an iPad and a Mac: asked for a copy Apple's players read, the bridge converts the file once with ffmpeg (H.264 and AAC, or AAC for a song) and keeps the copy for a week; without ffmpeg it says so and the app says the file cannot play there.
- A conversation started from a Tailscode that shows the files a reply names begins with a note telling Claude to write a picture's, a video's or a song's absolute path to show it; conversations started from older apps keep the note that says to open a picture with Read.

## 1.39.0 — 2026-11-27

- A video or a song an agent names plays in Tailscode: `/files/raw` now answers byte ranges, and `POST /files/ticket` hands a player a link to that one file that needs no password, good for as long as it is being watched (six idle hours, forgotten on restart). A plain read keeps its size cap. The note Claude starts with now says that writing a video's or a song's absolute path shows it as a player. It shows in the Tailscode builds that follow this release; older apps never ask.

## 1.38.1 — 2026-11-21

- Experts are now called Masters, as in Tailscode: the brief a task starts with and the bridge's own messages about them say master. Nothing you saved moves or is renamed, and every Tailscode that says Experts keeps working.

## 1.38.0 — 2026-11-21

- A terminal on this machine, from any Tailscode: the bridge now opens your login shell on a pseudo-terminal of its own, in the folder the chat works in, and keeps it. Close the app, lose the connection or pick up another device and the same shell is there with its folder, its scrollback and whatever was running. That is also what gives the App Store's Mac build and the phone a terminal, since they cannot start a shell of their own. A split aimed at the terminal now starts its chat on this machine in the folder the shell stands in. A command running in a terminal holds a restart or an update the way a running turn does; a shell left idle at its prompt with nobody reading is closed after twelve hours. It is the same reach the bridge already gives, behind the same password or tailnet identity. It shows in the Tailscode builds that follow this release; older apps never ask.

## 1.37.2 — 2026-11-20

- A task you went on with after its debrief is debriefed again when you finish it, and the notebook changes you had not yet decided are carried into the new debrief instead of being lost or blocking it.

## 1.37.1 — 2026-11-20

- Builds on the Linux release image: the spawn extensions an expert's commands use are found when the bridge runs, so 1.37.0, which never published, ships as this release.

## 1.37.0 — 2026-11-20 (not published)

- Experts: a machine now keeps standing roles you give work to. Each task is a fresh conversation that starts with the expert's brief — its charter, the skills it loads first, its notebook, its latest journal entries, the devices it works with as the machine just found them (connected, locked, or held by another task) and any guard that is failing — so nothing depends on one long chat surviving. Finishing a task, or starting the expert's next one, writes a journal entry and proposes notebook changes that you accept or skip in Tailscode; nothing is written until you do, and a retired note keeps its reason. A notebook can be a memory folder you already keep, and guards are commands that must keep passing, checked on their own clock. The next Tailscode release on every platform shows them.

## 1.36.0 — 2026-11-20

- Claude is told that Tailscode now shows only the pictures it names: a screenshot it reads to check its own work stays out of your chat, and one it wants you to see it reads and names by its file. Takes effect in new chats and after a chat compacts.

## 1.35.0 — 2026-11-16

- A background command or agent finishing no longer reads as something you typed. The bridge now says the line is the harness's own, and Tailscode 1.84 draws it as a quiet note between turns ("Background command finished: …") instead of a prompt in your voice. Older apps get the same sentence they always did.

## 1.34.0 — 2026-11-16

- A notification about a chat you have since read comes down by itself: read it at your computer (or anywhere) and this bridge tells every phone still showing its alert to take it away, and ends its finished Live Activity.

## 1.33.1 — 2026-11-16

- A Live Activity keeps up with a chat past its first turn: a message you queued while the agent was working used to start its turn before the card heard the previous one end, so the card settled on "finished" and stayed there while the new turn ran. The card now always hears a turn end before the next one begins, and comes back for it.

## 1.33.0 — 2026-11-16

- Notices the phone raises itself (opencode, Oh My Pi) follow you too: while you're at your computer the phone hands them to this bridge, which sends them through Apple's push once you leave, unless you opened the chat at the computer meanwhile.
- A restart never lets a held notice out while you're still at your desk, a look at a chat is dated to when it happened, and a quiet phone's Live Activity ends without opening the island even when this bridge cannot start its cards.

## 1.32.0 — 2026-11-16

- Your phone stays quiet while you're at your computer: a desktop Tailscode tells this bridge whether you're in front of it, and a phone that asked to be quiet there has its notices held, gets no new Live Activity and no island opening at the ending; once you've been away for the time it chose, or lock the screen, it gets every held notice you have not already read.

## 1.31.0 — 2026-11-16

- A phone learns that this bridge starts its Live Activities: registering a device now answers whether the bridge took its start token, so a phone hands the token over again to a bridge that updated since it last registered, without being relaunched.

## 1.30.0 — 2026-11-16

- A turn you start anywhere gets a Live Activity on your phone. A message sent from a desktop, drained from a queue, run on a schedule or begun by Claude Code itself starts a card on every phone and tablet that follows turns started elsewhere, a few seconds in, even while the phone is locked, as the Tailscode build that follows this release asks; the card is then kept current like one the phone opened itself. Muted chats and phones that turned it off get none, and a phone that already has the card is never given a second.
- A conversation followed on two devices keeps both cards current, each opening its island at the ending the way that device chose.

## 1.29.0 — 2026-11-16

- A Live Activity the bridge pushes to a locked phone shows the whole tile, as the app's Agents wall does: the agent's latest steps in plain words, its plan, the files and lines it changed, the last minute of its pulse, the model answering, ultracode, and the question it stopped on; once the turn ends, what the agent said last. Only facts travel, so the phone writes the words in its own language.
- A card whose agent has gone quiet for 45 seconds says so on the Lock Screen, counting how long, instead of looking busy.
- When a turn ends the Dynamic Island can open on how it ended, silently or with a sound, as chosen in the Tailscode build that follows this release; older apps ask for nothing and their cards settle in place as before.

## 1.28.1 — 2026-11-15

- The quick calls that name your conversations no longer flash up in the session list as conversations of their own while they run: they save no session at all.

## 1.28.0 — 2026-11-15

- Claude knows its replies are read in Tailscode. Every new chat starts with a short fixed note, added after Claude Code's own instructions rather than in place of them, saying you may be away from the machine, which Markdown the app shows and that pictures written as Markdown, HTML, Mermaid and LaTeX show as text, that it can show you an image by opening it, and that notifications show only its first sentence or two, so it leads with the outcome. A chat that already exists picks it up at its next compaction. `BRIDGE_CLIENT_NOTE=0` turns it off.

## 1.27.0 — 2026-11-15

- Claude's usage is reported the way Anthropic's limiter sees it. The usage page rounds to whole percents, so a week at 99.5 % read as used up for the half hour it went on answering; the bridge now takes the exact figure and Anthropic's own verdict from the last reply a chat got, so the apps say used up when requests are actually refused, and not before.
- A week that has reset no longer reads as used up until the next check: a reading taken before a reset is read again right after it, even while the bridge is waiting out failed reads, and a reading served from the cache says it is cached and shows a reset week as reset.
- The weekly reset time is shown as exact rather than "about", since Anthropic states it.

## 1.26.0 — 2026-11-15

- A chat that finished while you were away says what the agent said. The list of chats now carries the opening of the last answer for each chat you have not read yet, so the app can show it under the chat's name instead of the word "Finished". It shows in the Tailscode builds that follow this release; older apps ignore it.

## 1.25.0 — 2026-11-14

- Stop works when pressed right after sending. A stop in the second or two while Claude was still starting was lost, and the message ran to its end; now the turn is stopped before the message reaches Claude.
- A message sent within ten seconds of pressing Stop is no longer killed by that stop. The stop's timer ended whatever turn was running when it fired, so the next turn died ten seconds in with a cut-off answer.
- Deleting a chat while it is working no longer leaves the machine thinking a turn is still running. That kept the machine from ever counting as quiet, so a waiting update never installed, and the chat's uploaded pictures and files are now deleted with it.
- Stop works on a turn the bridge kept running across its own restart, and a message you sent while that turn ran goes once it finishes instead of waiting for the next one.
- The bridge no longer hangs waiting for a program that has already finished. Starting several at once could hand one program another's exit signal, so the bridge waited for good, and a fake engine in the test suite hung about one run in six; programs are now started one at a time, and every one is let go once it exits.
- An idle bridge spends about a quarter of the CPU it did: checking which conversations changed now reads each file's date directly, and the look at running processes skips the ones that cannot be Claude.
- A store or conversation file this bridge cannot read is kept aside as `*.unreadable-*.json` instead of being overwritten with nothing, and a restart no longer rewrites every conversation file.
- Security: a diff request can no longer be turned into a command that empties a file, the file browser no longer hangs on a named pipe or streams /dev/zero, and the password is compared in constant time.
- A single failed look at Tailscale no longer locks every device on your tailnet out for ten minutes; it is tried again five seconds later.
- A chat's title run that outlives its minute is killed rather than left holding the chat's titling for good, and turning automatic updates on or off with a malformed request answers 400 instead of an error.

## 1.24.0 — 2026-11-13

- Each workflow agent now says which run fanned it out (`runID` on `GET /sessions/:id/agents`, the same id the Workflow call answers with), so Tailscode puts every agent on the card of the workflow that ran it. A chat that ran several workflows showed nearly all of their agents on the newest card, 1,816 in one, while the runs that did the work said no agents had appeared yet.

## 1.23.0 — 2026-11-09

- A long conversation from before chapters gets them too. The first time a chat with six or more of your messages is opened, the bridge splits its history into chapters once, with a line on what each one came to, and every device showing it updates. A chat that already has chapters keeps its own.

## 1.22.0 — 2026-11-09

- A long conversation keeps its chapters. Each time the topic moves on, the bridge now opens a new chapter at the message where the new work began, instead of only overwriting the title, and once a chapter closes it writes one sentence saying what that stretch did. Tailscode shows them as headings in the chat and as a list you can jump from. A reworded title for the same work renames the chapter rather than starting another.
- A rename you give a chat sticks, and its chapters still follow the topic underneath it.
- A failed title check is tried again at the next message instead of being taken as "keep", and two checks never race each other.
- A chat with an agent that names its own conversation is no longer renamed back and forth by the bridge every turn.
- A fork carries the chapters it was cut from and takes its first title from where its own part began.

## 1.21.1 — 2026-11-08

- A message sent while a chat's background work runs is taken again. Once a turn that left a workflow, a subagent or a background command running had been over for 45 seconds, every message to that chat was refused with "This session is running on the server right now" until the work finished, because what the work's agents wrote was taken for somebody else working in the chat. While the bridge's own Claude process carries the work, and for 45 seconds after it ends, its agents' writes are known as the bridge's own; a chat whose conversation a terminal is writing is still refused.
- The usage card names the 20× Max account Ultra and the 5× one Max, with no multiplier beside either.

## 1.21.0 — 2026-11-06

- A push says the work is done when the work is done, not when a turn is. A turn that leaves a background command, a subagent or a workflow running, that a queued message follows, or that Claude follows on its own once that work finishes is one stretch of work, and the phone hears about it once, ten seconds after nothing is running, carried or queued any more, with how long the whole stretch took and every tool it ran. A turn that stops to ask still pushes at once.
- Each phone decides what it hears. A device registers its rules with its token (finished work when it is done, every turn, only failures or never; only for work longer than a minimum; approvals and questions on or off; muted chats), and the bridge applies them per device. A phone that registered before the rules existed gets the default, finished work when it is done.
- `GET /sessions/:id/wait?until=settled` holds the phone's background wait until the work settles and answers `settled: true` for the whole stretch; `/status` says `turnWait: 2`.

## 1.20.1 — 2026-11-06

- The Mac build no longer crashes when a request's body (a message, a queued message, a rename) reaches it after its headers, as it often does from a phone on a cellular network: since 1.18.0 the Mac bridge died on them ("The network connection was lost" in the app) and launchd restarted it, over and over. The code was right; the Swift 6.3 compiler of Xcode 26 miscompiled the wait for the body (swiftlang/swift#84793). Releases for the Mac are now built with Xcode 27, and every release is started and sent a late body before it is published.

## 1.20.0 — 2026-11-04

- Hosts DeepSeek Harness, DeepSeek's open-source coding agent: its own `dsh` when it is on PATH, otherwise `npx @deepseek-ai/dsh --profile acp` with nothing installed, and a DeepSeek API key kept on the machine like any other agent's. Its models (DeepSeek V4 Flash and Pro, and any provider set up in dsh) and reasoning levels come from its own session. The ACP registry does not carry it, so an agent the bridge knows that the registry lacks is now listed wherever its runtime is, ready to add from the app.
- An agent's tool call that has no ACP kind but is named for a Claude Code tool (`bash`, `write`, `edit`, `grep`, `todo_write`, …) is drawn as that tool: DeepSeek Harness's shell commands, file writes and edits, searches and task lists show as Bash, Write, Edit, Grep and the task board instead of bare names.
- A message queued behind an agent's turn now reaches the agent when that turn ends. Until now ending the turn closed the queued one before it was sent, leaving an empty answer.

## 1.19.0 — 2026-11-04

- `GET /sessions/:id/context` answers what fills a conversation's context window as Claude Code itself counts it: the system prompt, tools, memory files, skills, agents, the messages split by kind, the buffer held back for auto-compaction, the window and where auto-compaction starts. It asks the process holding the conversation, or one started on its transcript, so it costs no turn and no request to the model; the app's Range sheet shows it as measured rather than estimated.
- The session store is split: `sessions.json` is an index of every conversation without its messages, and each conversation's messages live in `conversations/<id>.json`, written only when they change. On a machine with 618 conversations the index is 216 KB instead of 243 MB and a turn's end writes in 17 ms instead of a second. The first start splits the old file on its own. A bridge older than 1.19.0 started on the split store shows conversations without their messages until it is updated again; nothing is lost.

## 1.18.0 — 2026-11-04

- Answers that are whole documents — a transcript, the session list, analytics — go out gzipped to any client that asks, which every app does on its own: a long conversation that was 6.2 MB on the wire is 1.5, the list 42 KB instead of 184. Event streams are never compressed.
- `GET /sessions` is tagged like a transcript, so a client holding the list it last read is answered 304.
- A turn waiting on Anthropic between attempts says so: a `retry` frame with the attempt, the reason, the HTTP status and when it tries next, closed by the next answer or the end of the turn, and `GET /sessions/:id` carries the wait a turn is in. Until now a turn retrying an overloaded model for minutes looked like one thinking hard.
- `/status` reports `"detail": 1`: the session read answers the goal, the cut-off turn and the provider wait as the whole word on each, so an app refreshing a conversation asks for none of them separately.
- A failed turn's push no longer says "Done in …" on a phone whose notification extension leaves the alert as sent.
- Live answers no longer stall for a second whenever a turn anywhere on the machine ends. The session store, every conversation with its messages, was re-encoded whole on the store's actor at each settle; it is now written off the actor, re-encoding only the conversations that changed, in the same format.

## 1.17.0 — 2026-11-03

- Hosts any agent that speaks the Agent Client Protocol beside Claude Code — Hermes, Gemini CLI, Codex, goose, Kimi CLI, Qwen Code, GitHub Copilot and the rest of the ACP registry — on the same port and in the same session list, with nothing else to install or pair. An agent is found on PATH, run through npx or uvx, or downloaded from the registry and checked against its sha256; it is ready only once it has answered a real session. `GET /agents`, `/agents/registry`, `/agents/models`, and presses to add, prove, install, give a brain, keep a key and sign in.
- Gives Hermes a brain with one press: any model server already on the machine (llama-swap, ollama, LM Studio, vLLM), named the way the server names its models, or a provider key kept on the machine in a 0600 file.
- Keeps schedules on the machine, so a question asked every morning is asked whether or not any app is open: `GET/POST /schedules`, `PATCH/DELETE /schedules/:id`, `POST /schedules/:id/run`. Runs go into one conversation that remembers by default, a run with nothing new stays quiet (no push, not unread) while a failure always speaks, and a machine that was off asks once for what it owed and records how many times it missed.
- `/status` reports `agents` and `schedules`, and `/stream` carries a `machine` frame when either changes.

## 1.16.0 — 2026-10-23

- A message queued behind a running turn now lives on the bridge, so every device on the conversation shows the same queue and can edit or cancel it, instead of the phone that queued it being the only one to know. `GET /sessions/:id/queue` reads it; `POST /sessions/:id/queue` adds an item under the client's own id (idempotent, and started at once when nothing is running), `PATCH` and `DELETE /sessions/:id/queue/:qid` change or cancel one that has not started (`409 already_started` once it has), and `POST /sessions/:id/queue/resume` lets a paused queue run. Every change is a `queue` event carrying the whole queue, `GET /sessions/:id` carries `queue` and `queuePaused`, and `/status` reports `"queue": 1` so an app can tell a bridge that holds one.
- A queued message is not in the conversation until it starts: its user message is written when its turn begins, not when it was queued. The bridge starts the next one when a turn closes, a compaction included.
- Stop pauses the queue instead of throwing it away, and a new message, an enqueue or Resume lets it run again. A queue survives a restart, attachments included, and comes back paused so nothing runs unattended after a crash.
- An older app sending while a turn runs still works: its message joins the queue like any other, so a newer app sees it.

## 1.15.4 — 2026-10-23

- A compaction is announced once and always closed, so a chat no longer shows it compacting until the app is restarted. The CLI repeats its compacting status while an automatic compaction writes its summary, and only the first of them now starts one. The result and the boundary record are one seam in either order, a failed result is a failure rather than a seam, and a turn that ends on a compaction the CLI never finished (a process that died, a stop) now says so.
- opencode Go's usage card reads the account's own status: the plan, the real dollar ceilings and both ends of every window, with the reason in one place when it cannot answer. A cache from the estimate era is never served as current data, and two machines on one account fold into one card.

## 1.15.3 — 2026-10-21

- Installing over a bridge that launchd already starts now leaves one running. Waiting for the job to come back after `bootout` also matched the job that was still on its way out, so the installer returned as though it had loaded the new one and the job then disappeared, leaving the machine with no bridge at all. It now waits for the old job to be gone before loading the plist, and asks again until launchd takes it.

## 1.15.2 — 2026-10-21

- Installing a release over a bridge that systemd already runs now restarts it into the new program. `systemctl enable --now` does nothing to a unit that is already active, so the archive landed in `~/.claude-bridge/bin` while the old program went on serving and `--version` still answered with the one it replaced; the installer enables the unit and then restarts it, which starts a stopped one just as well.

## 1.15.1 — 2026-10-20

- Installing over a bridge that a launchd job already starts no longer leaves the machine without one. `bootout` answers before the job is actually gone, so the `bootstrap` straight behind it was refused with "Input/output error" and the installer stopped there — job unloaded, program no longer running; it now keeps asking for a few seconds instead of taking the first refusal as the answer.

## 1.15.0 — 2026-10-20

- A turn's push now says what happened, not only that it did. Beside the English alert it carries a `notice`: how long the turn took, how many tools it ran, how many lines it added and removed, the first of what it answered, the question it stopped on with its options, or the error and the prompt that failed. The phone writes the sentences in its own language from those facts and draws the buttons, a reply field and a long look from them. The alert also names its `category`, `relevance-score` and `target-content-id`, and a question is marked time sensitive. A phone that does not read the notice shows the same alert as before. The whole body stays under 3,800 bytes: the answer is shortened first, then the prompt, then the options' reasons.

- opencode Go usage is read from the account's own status instead of guessed from this machine's database. The card now carries the plan (Go or Go Plus), the real dollar ceilings and the exact start and reset of each window, and the 5-hour window is named as a session rather than a rolling window. A reading that cannot be taken is the last good one marked cached, or the server's reason with a short code; no zero estimate is invented. The snapshot names the account, so two machines signed into one Go account fold into one card and a machine that failed is named rather than becoming part of the live provenance. The `BRIDGE_OPENCODE_DB` and `BRIDGE_OPENCODE_GO_LIMITS` settings are gone.
- Quota timestamps are read and written by value styles rather than Foundation's shared formatter, so two quota routes asked at once cannot crash the bridge on Linux.
- Installing no longer needs Swift or git. The installer downloads a prebuilt program for the machine (Linux x86_64 and aarch64, macOS on Apple silicon), checks its SHA-256 and starts it, in seconds instead of a long build. It builds from source only when there is no program for the machine, the download fails or does not check out, or `--from-source` asks, and then says why in one sentence and where to get Swift if it is missing.
- The installer looks at the machine first and says in plain words whether Tailscale is installed and signed in and whether Claude Code is installed and signed in, carries on either way, and ends with what is actually left to do. `--no-service` installs everything except the service. The bridge answers `--version`, and refuses an argument it does not know rather than starting a second server.
- A machine installed from the prebuilt release now updates itself from Tailscode like any other. It looks for a newer release by reading the release's version pointer (one conditional request at most every five minutes, tolerant of being offline), tells the app what is new from that release's changelog, and runs the installer it kept from its own archive, which refuses any download whose checksum does not match and leaves the running program alone when one does not. Everything the app reads keeps its shape; the quiet wait before a restart, the job steps and the unattended policy are the ones a source install has.
- `claude-bridge pair` prints the link and the QR code Tailscode scans to find this machine, and the installer ends with it. It names the machine by its Tailscale name (or address) and says plainly when it is not on a tailnet; the password goes into the link only when the machine does not trust its tailnet. `--link-only` and `--json` are for scripts.
- Release archives now carry the installer they were made with, and each release publishes `CHANGELOG-<version>.md` beside them.
- The installer's time limit on the programs it asks things of no longer leaves a sleeping timer behind for the rest of the limit.

## 1.14.0 — 2026-10-10

- The bridge now keeps what a person decides about each conversation — saved, pinned, archived and when it was last read — so every device reads the same answer from the machine that holds the chat. `PATCH /sessions/:id` takes `pinned`, `archived` and `read` (`seen` or `unread`) beside `saved`, each stamped with when the person decided so a phone that was offline cannot overrule a later choice, and every conversation in a listing or a live `list.upsert` carries them. `/status` reports `marks` so a client can tell a bridge that holds them from one that does not.

## 1.13.2 — 2026-10-10

- A phone that comes back after a long absence is no longer replayed the whole of what happened meanwhile. A client more than a thousand frames behind is told its window is gone and joins at the present, so it reads the conversation once instead of watching hours of text deltas and list moves arrive one at a time.

## 1.13.1 — 2026-09-27

- The Live Activity stops saying a tool is running once it has finished: between tools the card reads *Thinking…* again, keeping the last tool as context, where it used to say *Running Bash* for as long as the model thought about what to do next.
- A finished turn's card leaves the Dynamic Island on time again. Starting a Live Activity for one chat made the phone hand over every other card's address, and the bridge took that for a new turn, forgot the card had settled, and never took it off the island; the phone could show *Done* there for hours.
- A turn somebody stopped takes its card down at once instead of leaving *Cancelled* on the Lock Screen for an hour.

## 1.13.0 — 2026-09-25

- A new route, `GET /sessions/:id/wait`, answers only once a turn ends or stops to ask you something — a background URLSession can hold it while the app is closed and be woken by the answer, with nothing passing through Midgar or Apple. `/status` reports `turnWait` so a client can tell a bridge too old for the route from a session it does not know.
- `POST /push/device` now says whether this bridge actually holds an APNs key (`delivers`), so a client can tell a real push from one an old bridge only pretended to accept.
- A turn stopped or failed right before a restart (a self-update's `exit(0)`, say) now settles as `cancelled`/`failed` on `/wait` rather than a plain `finished`: the stop and the failure are now written to the turn's journal record as they happen, not just held in memory.

## 1.12.1 — 2026-09-25

- The bridge no longer grows by gigabytes a day until Linux kills it, taking every running chat with it. Checking which chats a live Claude process still serves leaked a little memory for every kernel thread on the machine, every two seconds, and a busy day added up to 15 GB.
- A client that drops its live connection no longer leaves the bridge holding a dead subscriber and re-reading that chat's transcript every second for the rest of its life.

## 1.12.0 — 2026-09-24

- On a Mac, Tailscode can tell whether the bridge has Full Disk Access and walk you through giving it: one press opens System Settings at the right list on the Mac with the bridge shown in Finder beside it, and the app notices the moment the switch is on. Without it, macOS stops an agent at a permission dialog on a screen nobody is watching.

## 1.11.3 — 2026-09-24

- On a Mac, 1.11.2's signed build was removed by macOS as malware ("Malware Blocked and Moved to Trash") and refused at every launch after. Builds are signed ad hoc again, under a requirement that names the bridge rather than the exact build, so privacy permissions still carry over between updates without a certificate.

## 1.11.2 — 2026-09-24

- On a Mac, the bridge stops asking for its privacy permissions again after every update: each build is now signed with a certificate from the Mac's keychain, so a permission given once carries over to later builds. The first update after this one asks one last time. A Mac with no signing certificate keeps asking, and the update log says so.

## 1.11.1 — 2026-09-24

- Pressing Restart on a bridge with a newer build waiting no longer gets refused with "already running the build in its checkout" when that build landed soon after the bridge started.
- A restart takes seconds rather than a minute and a half: helper processes that ignore the stop signal are ended after 15 seconds instead of 90. Existing installs pick this up the next time the installer writes the service.

## 1.11.0 - 2026-09-23

- Reopening a chat, or coming back to one after the phone slept, no longer downloads the whole conversation again when nothing in it changed: Tailscode 1.55 asks whether it moved, and the bridge answers in a single line instead of resending it.

## 1.10.1 — 2026-09-23

- A chat is dated by the last thing said in it: it no longer moves up the list half an hour after it went quiet, and a restart no longer moves every chat it had open to the top.

## 1.10.0 — 2026-09-23

- Updates are followed step by step — download, build, waiting for idle, restart — and every update reports how it ended and which version it landed on.
- The app shows what is new in an update, read from this changelog.
- Live Activities stay on the Lock Screen after a turn finishes, showing how it ended, until you open the chat.

## 1.9.2 — 2026-09-23

- A chat that used agents stops showing as live once its last agent reports back.
- Nested agents are answered where they report, and a background agent whose CLI is gone is shown as gone.

## 1.9.1 — 2026-09-17

- Stopping background work asks Claude Code to stop it, so agents, workflows and shells all end the same way.

## 1.9.0 — 2026-09-16

- A background shell that is stuck is ended and reported, and background work says how long it has been running.
- Background work can be stopped from the app.

## 1.8.3 — 2026-09-16

- A /compact lands once instead of twice, and a compacted chat goes idle when the compaction ends.

## 1.8.2 — 2026-09-16

- A turn that goes silent, or a background shell that disappears, now ends on its own instead of staying live until a restart.

## 1.8.1 — 2026-09-11

- A finished answer is no longer published twice at the end of a turn.

## 1.8.0 — 2026-09-06

- Work Claude Code keeps running between turns is reported, so a chat waiting on a long command shows as working rather than finished.

# Changelog

User-visible changes per version. The release workflow uses the matching section as the release notes.

## Unreleased

### New

- Diffs and the merge page colour many more files: Blood, Markdown, LaTeX, Clojure and other Lisps, Erlang, OCaml, Pascal, Ada, VHDL, Verilog, Fortran, Visual Basic, Nim, assembly, batch files, shaders, GraphQL, and also by name, such as CMakeLists.txt, .gitignore, .env and Jenkinsfile ([#146](https://github.com/ottopuslabs/otto-gui/issues/146))

## 0.9.0

### New

- When a hook such as pre-commit or commit-msg stops a commit, a window says which one it was and shows all it said. Explain with AI tells in a few sentences why, and what to do: in which file and line, or with which command. A click opens the file in your editor, and Copy as Prompt hands the whole thing to your own agent. Files in .ottoignore stay on your Mac here too, with the lines about them ([#45](https://github.com/ottopuslabs/otto-gui/issues/45))
- In a conflicted file, see what each side changed outside the conflicts, in that side's colour, and take or ignore each change with one click. Take Non-Conflicting and Ignore Non-Conflicting do it for all of them at once, from both sides or from one, and never touch a conflict. Each side now shows its own version of the file, and ⌘Z takes every step back ([#38](https://github.com/ottopuslabs/otto-gui/issues/38))
- Ignore Whitespace, in the same page's menu, hides changes that are only spaces, indentation or empty lines. A conflict about nothing else is marked Only whitespace, and Take Non-Conflicting decides it too ([#38](https://github.com/ottopuslabs/otto-gui/issues/38))
- Say in your own words what git should do: press ⌘K, or choose Tell Otto What to Do… in the Repository menu, and type something like “squash the last three commits” or “move this commit to a new branch”, in any language. An agent turns it into steps, and your history shows how they will leave it: commits to come in green, those that go struck through, branches where they will be. Nothing runs until you agree, and names of new branches and commit messages can be changed there. The steps are Otto's own operations, never commands from the agent, and ⌥⌘Z takes all of them back at once. Conflicts that are likely are said beforehand. When a step fails or has conflicts, Otto stops there and shows which ones ran. Your words, names of branches, tags and stashes, and commit messages are sent; when a commit has no message, its changes are sent too, and the agent writes one. Pushing and deleting on a remote are not part of it ([#44](https://github.com/ottopuslabs/otto-gui/issues/44))

### Changed

- A new version of Otto is announced at the bottom of the sidebar, above your name, instead of by an arrow in the toolbar that looked like Pull. With the sidebar hidden it is in the toolbar, now with its text ([#133](https://github.com/ottopuslabs/otto-gui/issues/133))
- Otto reads the repository while its window is being made, so a large one is on screen a little sooner after launch ([#6](https://github.com/ottopuslabs/otto-gui/issues/6))
- Scrolling a history with many branches side by side takes less work ([#6](https://github.com/ottopuslabs/otto-gui/issues/6))

### Fixed

- A checkpoint, stash or branch chosen while Otto is still reading the repository stays chosen ([#6](https://github.com/ottopuslabs/otto-gui/issues/6))
- The history no longer jumps back to the chosen row when more commits load while you scroll down
- The commit column stays in the window when the graph gets wider while you scroll
- Hooks that look for their files by a pattern, such as `git diff --cached -- '*.ts'`, find them in a commit made with Otto too. They found none before, and let through what they stop in a terminal ([#145](https://github.com/ottopuslabs/otto-gui/issues/145))

## 0.8.1

### Fixed

- Security improvements in AI requests and in Open in Editor. Updating is recommended

## 0.8.0

### New

- Review a pull request that is already open, whoever opened it: check its branch out and Otto shows the pull request above your files, with its title, author and number of comments. Review Changes compares it with the branch it goes to; there, comment on lines, answer, or have an agent review it. Post Review… sends your message and the suggestions you kept straight to the pull request, on GitHub and GitLab. Nothing is pushed, and Otto says when the pull request has commits you don't have yet ([#114](https://github.com/ottopuslabs/otto-gui/issues/114))
- Resolve comments on a pull request from Otto, and reopen them, under their line or in the window with all comments; Post and Resolve answers and resolves in one step. Comments are grouped by whose turn it is, for the one whose pull request it is and for those who review it: a comment waits for you when somebody answered, or when the line you wrote about was changed since. A bar above the diff says how many are open and goes from one to the next across files ([#131](https://github.com/ottopuslabs/otto-gui/issues/131))
- A review now marks tests that are still there but check less than before, such as a removed assertion or an expected value changed to fit. Their files come first, together with those that lost tests ([#40](https://github.com/ottopuslabs/otto-gui/issues/40))
- ⇧⌘R reviews with AI what the window shows: the uncommitted changes, a commit, or the branch ([#40](https://github.com/ottopuslabs/otto-gui/issues/40))
- Ask the history a question: type `?` in the search field and then what you want to know, such as “when did we change the login?”, in any language, and press Return. An agent reads what the commits say about themselves and lists the ones that answer it, each with the reason, and its whole answer appears in a message box over the window, which you can close and open again. Copy Hashes in that box gives them as a search, and shows that it did, such as `sha:1a2b3c4d5e 6f7a8b9c0d`: pasted into the search field, it shows the same commits later without asking again. The search field shows that the agent is at work, and pressing Return again doesn't send the question twice. Ask AI beside a search's results does the same with what you searched for. In a long history Otto first picks the commits that fit by words, files and dates ([#48](https://github.com/ottopuslabs/otto-gui/issues/48), [#127](https://github.com/ottopuslabs/otto-gui/issues/127), [#129](https://github.com/ottopuslabs/otto-gui/issues/129))
- Draft release notes: right-click a tag, or choose Draft Release Notes… in the Repository menu. An agent reads the commit messages since the version before and writes what users will notice, in the style of your CHANGELOG.md, with links to the issues. You see which commits each line comes from and which are in none, edit the draft, and copy it or insert it into CHANGELOG.md. ⌥⌘Z takes it out again ([#50](https://github.com/ottopuslabs/otto-gui/issues/50))
- See what will go before a push: Push and ⇧⌘P now open a window with the commits the remote doesn't have yet, their files and diffs, one by one or all together, and the branch they go to. Return pushes exactly what is listed, Esc leaves everything as it is. If the remote has commits you don't have, Otto says so first and offers to pull them right there, and a force push shows which ones it would remove ([#117](https://github.com/ottopuslabs/otto-gui/issues/117), [#126](https://github.com/ottopuslabs/otto-gui/issues/126))

### Changed

- Copy any part of a diff's text, in commits, files and pull requests: select it with the mouse, from a single word to many lines, and press ⌘C. A double-click selects a word and puts a cursor there that the arrow keys move; Esc or a click outside the diff brings back ↑ and ↓ from change to change. Dragging over the line numbers selects whole lines, with a Copy N Lines button above them. Side by side, only the side you drag over is copied, and comments that arrive leave your selection where it is ([#130](https://github.com/ottopuslabs/otto-gui/issues/130))

### Fixed

- When git fails, Otto says in plain words what is in the way and what to do, in your language, and names the files or branches. Anything else shows git's own words without its hints and progress, and Copy Git’s Output has all of them. A pull that stops on conflicts says so and in which files ([#128](https://github.com/ottopuslabs/otto-gui/issues/128))
- The window no longer gets smaller than its panes fit in, so nothing is cut off at its edge. A file list that was dragged wide gives way in a small window and gets its width back later, and the buttons after a refused push of a new test pool stay inside the window ([#125](https://github.com/ottopuslabs/otto-gui/issues/125))
- The switch between one column and two above a diff shows which one is chosen: its icon had the colour of the fill behind it, in light and dark mode ([#124](https://github.com/ottopuslabs/otto-gui/issues/124))
- Resolve All with AI no longer seems to do nothing: it opens the conflicts, where you see the agent work and its proposals arrive in the results. Asking again in a file fills reopened conflicts every time, and when proposals can't be written in, Otto says why ([#119](https://github.com/ottopuslabs/otto-gui/issues/119))
- Merging by dragging a branch onto another: the toolbar shows that the merge or rebase is running and what came of it, also when there was nothing to merge. One asked for while something else runs waits for its turn. A branch that is open in another worktree is pointed out right after the drop, the question stays open when the list scrolls, and its buttons are just Merge and Rebase ([#121](https://github.com/ottopuslabs/otto-gui/issues/121))
- Pull works when you and the remote both have new commits and git has no `pull.rebase` or `pull.ff` setting: it merges, as ⌥⌘Z can undo, instead of showing git's explanation of its settings
- A commit that a hook stops shows what the hook said every time. When the hook ended early, Otto could show “Broken pipe” or quit instead

## 0.7.0

### New

- More AI to choose from in Settings: OpenCode, GitHub Copilot and Grok through their own sign-in, models running on your Mac with Ollama or LM Studio, Gemini, Hugging Face and OpenRouter with an API key, and any other server with an OpenAI-compatible API by its address. Each has its own model and reasoning, and works for commit messages, conflicts, reviews, summaries and pull request texts ([#97](https://github.com/ottopuslabs/otto-gui/issues/97))
- Releases & Environments (Environments in the sidebar, ⇧⌘E): every branch against your test pool, release candidates and each app's releases, and since when it is there. Otto suggests the environments from the repository's branches and tags. It says when a branch went on after its merge, was reverted, or is there under other commits because it was squashed or rebased. List what is in test but not released, or what is new in a release ([#95](https://github.com/ottopuslabs/otto-gui/issues/95))
- Rebuild a test pool after a release: Otto starts a new one from the release and brings back only the branches that are still being tested. It lists what goes in and what was released, and an agent can advise where git isn't sure. The new pool is built beside your work; when a branch conflicts, Otto offers the resolution the old pool had. You see how the files differ before it replaces the old pool, which is kept as a backup, and pushing is a step of its own ([#96](https://github.com/ottopuslabs/otto-gui/issues/96))
- Copy code from a diff: select lines by dragging or with ⇧- and ⌘-click, then press ⌘C or choose Copy from the right-click menu. Unchanged lines can be selected too, and so can the lines of commits and stashes ([#102](https://github.com/ottopuslabs/otto-gui/issues/102))
- Tidy up `fix`, `fix2`, `wip`: Otto notices such commits in a row and offers to join them, or select commits in the history and choose Tidy Up from the right-click menu. An agent proposes which ones are really one and writes a message for the result; you can split, join and reword before confirming. Or keep all commits and have only the last message rewritten. Commits already on the remote are pointed out and need a second yes, files stay untouched, and ⌥⌘Z brings the old commits back ([#46](https://github.com/ottopuslabs/otto-gui/issues/46))
- Split into Commits… sorts everything uncommitted into a series of commits: an agent proposes which changes belong together, down to parts of a file, and writes the messages. You move changes between commits, reorder, merge or drop them before anything is committed, and ⌥⌘Z takes the whole series back. Files kept from AI are left out and stay uncommitted ([#42](https://github.com/ottopuslabs/otto-gui/issues/42))

### Changed

- If the AI you chose in Settings isn't available, Otto says so instead of sending the request to another one

### Fixed

- Turkish: shorter texts, so that buttons are no longer cut off or push others out of the row. In a narrow window the review bar keeps Keep All and Open Pull Request in a menu, file names above a diff or a conflict get more room, and the commit button leaves a long branch name out instead of cutting it ([#107](https://github.com/ottopuslabs/otto-gui/issues/107))
- The chosen file can be read again in light mode: its name, folder and line counts are light on the dark fill, also in the lists of worktrees and checkpoints ([#108](https://github.com/ottopuslabs/otto-gui/issues/108))
- The history can be dragged taller than its commits, as far down as the window allows, and the handle beside or under it no longer sticks after being dragged past its limit ([#91](https://github.com/ottopuslabs/otto-gui/issues/91))
- A conflict on a file's first line has its Accept buttons in the merge page, as every other conflict does ([#111](https://github.com/ottopuslabs/otto-gui/issues/111))

## 0.6.0

### New

- Choose the agent's model in Settings, separately for Claude and Codex: one of the models the agent offers, or any other by name. Default leaves it to the agent's own settings, as before ([#71](https://github.com/ottopuslabs/otto-gui/issues/71))
- Choose how much the agent reasons, from the levels the model has. Higher levels get more time before Otto gives up ([#72](https://github.com/ottopuslabs/otto-gui/issues/72))
- Connect an agent with an API key instead of its own sign-in. The key is kept in the macOS Keychain and given only to that agent; if it is missing or refused, Otto says so and doesn't use the signed-in account instead ([#73](https://github.com/ottopuslabs/otto-gui/issues/73))
- Search the branch menu in the toolbar: type part of a name, choose with the arrow keys and press Return to switch. It lists the branches as the sidebar does, pinned, local and remote, in folders that open and close ([#79](https://github.com/ottopuslabs/otto-gui/issues/79))
- Otto notes what it did in the last ten minutes in a small file on your Mac, so that a crash can be understood: Help ▸ Show Activity Log in Finder. After a crash the file is kept, with the place where it happened. Otto writes no names of repositories, branches or files into it and nothing from their contents (only macOS's own error text, after some crashes, could have one), and sends it nowhere ([#82](https://github.com/ottopuslabs/otto-gui/issues/82))

### Changed

- Otto has a new icon: the one-eyed octopus is sharper now, diving with its arms behind it
- Review with AI has the same icon as the other things an agent does. Which agent it uses is chosen in Settings, no longer in its menu ([#81](https://github.com/ottopuslabs/otto-gui/issues/81))
- Softer whites: buttons, text and code no longer glare in dark mode, and the light mode's white surfaces are a quiet off-white. Still monochrome; with Increase Contrast on in macOS, text and buttons keep their full strength ([#80](https://github.com/ottopuslabs/otto-gui/issues/80))
- Stashes are easier to read. In the sidebar each has an icon and how many lines it adds and removes, and hovering lists its files. Above its files a stash shows its branch in the history's colour, when it was made and how much is in it; Pop stands out, and Delete is a small button away from the others ([#85](https://github.com/ottopuslabs/otto-gui/issues/85))

### Fixed

- When an agent fails, the message says what went wrong instead of showing the start of Codex's log or a warning beside Claude's answer
- The toolbar's branch and repository buttons no longer show a second edge under the pointer: the highlight fills the whole button ([#84](https://github.com/ottopuslabs/otto-gui/issues/84))
- Going through the history no longer uses a little more memory with every commit selected ([#83](https://github.com/ottopuslabs/otto-gui/issues/83))

## 0.5.1

### New

- Click a branch or a tag in the sidebar to see its history as a tree, without checking it out. A line above the history says whose commits these are and which branch is checked out, and leads back ([#64](https://github.com/ottopuslabs/otto-gui/issues/64))
- Worktrees are listed at the top of the sidebar once there are several, each with the branch checked out in it. Click one to see its history, double-click it to go to its window, right-click it for Finder, its path and removing it
- Checking out a branch that is open in another worktree says where it is and takes you there, instead of failing with git's message. Such branches carry the worktree icon in the sidebar. If the worktree's folder is gone, Otto offers to forget it and check the branch out here
- Manage Worktrees… in the Worktrees menu shows what is in every worktree, uncommitted and committed, with the diffs. Bring In as Branch commits the files you choose on the worktree's branch, or on a new one, with a message by you or an agent, and closes the worktree; several can go at once. Before anything is lost Otto names it, and ⌥⌘Z brings a closed worktree back with its changes. From there, check the branch out, merge it or open a pull request ([#62](https://github.com/ottopuslabs/otto-gui/issues/62))
- Pin a folder of branches to the top of the sidebar, as you can a branch: right-click it and choose Pin

### Better

- The worktree icon in the toolbar is a folder with a branch in it, and its menu names what each worktree has checked out
- Checking out a branch is plain to see: its row and the toolbar say so while it runs and once it is done, the history goes to that branch, and the checked-out branch is labelled HEAD in the sidebar
- Search always looks through the branch in view: the one you clicked, else the checked-out one, whatever the history is set to show. It says where it looked and how much it found, and searches all branches with one click. Results follow a checkout, a commit and a fetch ([#67](https://github.com/ottopuslabs/otto-gui/issues/67))
- A branch in a folder is listed by the rest of its name: `feature/login` is `login` under `feature`, for local and remote branches, tags and pinned folders. The whole name shows on hover
- Closing Local, Remote, Tags or a folder in the sidebar closes the folders inside it as well: opened again, it shows a short list instead of everything that was open before. A remote that is the only one stays open in Remote
- A commit you go to from a search or a parent link is shown in the history however far down it is
- Smoother movement in repositories with many branches: resizing the history no longer stutters, and hiding or shrinking it and closing the sidebar freeze for a shorter time

### Fixed

- Going back with Previous Change to a file that was only renamed no longer quits Otto
- One commit with a malformed author or date no longer keeps the whole history from being read ([#65](https://github.com/ottopuslabs/otto-gui/issues/65))
- A tag named like a branch shows its own name, not `tags/…`
- When the rest of a long history can't be read, Otto says so instead of ending the list there ([#65](https://github.com/ottopuslabs/otto-gui/issues/65))
- All Branches also shows commits made in another worktree without a branch, and branches whose name ends in `/HEAD` ([#65](https://github.com/ottopuslabs/otto-gui/issues/65))
- A worktree's window follows what happens in the others: commits, branches and worktrees that come and go
- The toolbar's search no longer hides branches in the sidebar ([#66](https://github.com/ottopuslabs/otto-gui/issues/66))
- Search finds İ, I, ı and i as the same letter, text that runs over a line break, and messages that aren't written in UTF-8. A search that fails says why instead of looking as if there were no matches ([#67](https://github.com/ottopuslabs/otto-gui/issues/67))

## 0.5.0

### New

- See what changed since a checkpoint: pick one in the toolbar's Checkpoints menu and Otto lists the files changed since, committed or not, with their diffs, and keeps the list up to date while an agent works. Restoring a checkpoint is now a button there and asks first, also whether to delete the files added since that git doesn't track yet; the ones Otto takes itself are under Automatic Checkpoints ([#41](https://github.com/ottopuslabs/otto-gui/issues/41))
- Delete checkpoints: one with Delete where its changes are shown, several with Manage Checkpoints… in the same menu. ⌥⌘Z brings them back. The ones Otto takes itself are now deleted after 30 days and no longer push out yours, which stay until you delete them ([#41](https://github.com/ottopuslabs/otto-gui/issues/41))
- Tests that a change deletes, takes out or switches off are pointed out: the file comes first in the list with a warning sign, and a note above its diff names the tests. In the uncommitted changes, commits, stashes and since a checkpoint, without AI. Tests that only moved or were renamed are not reported ([#40](https://github.com/ottopuslabs/otto-gui/issues/40))
- Review with AI: the speech bubble in the toolbar has Claude or Codex review the uncommitted changes, a commit, or everything on the branch. Suggestions appear as cards under the lines they are about, with how serious they are and, for small fixes, the code; keep, edit or dismiss each. A second request checks what the first one found, and only what holds is shown. The rules in the repository's AGENTS.md or CLAUDE.md count too. The comments are in the language of your commits, or in English or Turkish as you choose. Files kept from AI are not sent and are named, and the review changes nothing in the repository ([#40](https://github.com/ottopuslabs/otto-gui/issues/40))
- Files are listed in the order they deserve a look after a review: those that lost tests, then those with the most serious suggestions. A button above the diff turns that off ([#40](https://github.com/ottopuslabs/otto-gui/issues/40))
- Summarize with AI: what changed since a checkpoint in a few sentences, with a list of changes that open their files. It can be copied or used as the commit message, and says when files changed after it or were too large to read whole ([#41](https://github.com/ottopuslabs/otto-gui/issues/41))
- Write with AI in the pull request window: title and description from the commits and files that go into it, with the repository's template filled in ([#43](https://github.com/ottopuslabs/otto-gui/issues/43))
- Open a pull request without leaving Otto: from the current branch, or a new one started from the branch you choose, with the files you check committed first, and as a draft if you like. On GitHub and GitLab Otto uses your sign-in in their command line tools (`gh`, `glab`) and posts the suggestions you kept on their lines, from your account. On other sites, or without those tools, it pushes the branch and opens the site's page for the pull request. Signing as Otto Agent is a switch: with it, comments are headed Otto Agent and the commit names it as co-author ([#40](https://github.com/ottopuslabs/otto-gui/issues/40), [#43](https://github.com/ottopuslabs/otto-gui/issues/43))
- Read and answer the comments on a pull request in Otto: the changes of its branch show each thread under its line, with the replies, and a button above the files lists everything written on the pull request, resolved threads included. Point at a line and click the bubble beside it, or right-click it, to write a comment of your own. Answers and comments go out from your account as you wrote them. On GitHub and GitLab, through `gh` and `glab`
- Cancel a review or a pull request while it is under way. Nothing is pushed before you click, and until the push a cancelled or failed pull request leaves branch, index and files as they were. After it, Otto says what is on the remote and offers to delete the branch there, or to close the pull request ([#40](https://github.com/ottopuslabs/otto-gui/issues/40))
- Stop an agent that is writing a commit message, with the button beside its spinner

### Changed

- The daily update check asks ottogui.app first, and GitHub when the site can't be reached or for release candidates. It still sends only Otto's version, and tells us roughly how many people use Otto ([#30](https://github.com/ottopuslabs/otto-gui/issues/30))

### Fixed

- Commit messages stay as you type them: macOS no longer makes quotes curly, joins dashes or corrects names in them
- When Claude can't answer, because its sign-in expired for example, the message says so instead of showing raw data

## 0.4.0

### New

- Conflicts have a page of their own: the conflicted files at the side and the open one as a code editor, with the current and incoming version above and the result below. The result is the whole file as text, with highlighting, line numbers and ⌘Z. Accept the current lines, the incoming ones, both or the AI's proposal with one click, or type. Accept All Left and Accept All Right (⌥⌘← and ⌥⌘→) take one side for every conflict in the file, and one ⌘Z takes that back. F7 and ⇧F7 step between conflicts, the panes scroll together, and Show Base adds the lines before either side changed them. Back or Esc returns to the window as it was and keeps what you have begun ([#38](https://github.com/ottopuslabs/otto-gui/issues/38))
- Pin branches to the top of the sidebar: right-click a local or remote branch and choose Pin. Pins are kept per repository and follow a branch when you rename it in Otto ([#52](https://github.com/ottopuslabs/otto-gui/pull/52))
- Cherry-pick a commit somebody else wrote and Otto asks first: keep the original author, or become the author and credit them with a `Co-authored-by` line, and note the original commit in the message if you like. The details of a commit show who committed it when that is not the author ([#53](https://github.com/ottopuslabs/otto-gui/issues/53))

### Better

- The history shows the current branch until you choose otherwise; All Branches and Local Branches are in the menu above the graph and in View ▸ History ([#37](https://github.com/ottopuslabs/otto-gui/issues/37))
- With all or local branches shown, the checked-out branch comes first in the graph, above branches with newer commits ([#35](https://github.com/ottopuslabs/otto-gui/issues/35))
- The checked-out branch is at the top of Local in the sidebar, and so is the folder it is in; when it is pinned, it leads Pinned instead ([#36](https://github.com/ottopuslabs/otto-gui/issues/36))

### Fixed

- F7 and ⇧F7 go in the direction they should: which way both went was decided anew at each start
- A refresh while more of the history was loading no longer throws you back to the top ([#32](https://github.com/ottopuslabs/otto-gui/issues/32))

## 0.3.2

### Better

- The README links to Otto's website, [ottogui.app](https://ottogui.app) ([#28](https://github.com/ottopuslabs/otto-gui/issues/28))

### Fixed

- Settings ▸ Privacy shows the files that are never sent exactly as Otto matches them (`*.key`, `*.p12` and `id_rsa*` had lost their asterisks), and the tab is only as tall as its content ([#31](https://github.com/ottopuslabs/otto-gui/issues/31))

## 0.3.1

### Better

- The sidebar groups branches in three parts: Local, Remote (one folder per remote) and Tags, each with a count, open or closed as you left them. Local starts open, Remote and Tags closed ([#26](https://github.com/ottopuslabs/otto-gui/issues/26))
- All, local or current branches in the history: chosen from the small menu above the graph or View ▸ History (⌥⌘1, ⌥⌘2, ⌥⌘3), no longer from buttons in the sidebar ([#26](https://github.com/ottopuslabs/otto-gui/issues/26))
- Branches in a folder show their full name (`release/0.3.0` under `release`), and folders indent less ([#27](https://github.com/ottopuslabs/otto-gui/issues/27))

### Fixed

- With the sidebar hidden, the toolbar shows the repository's icon and name again, and the branch menu its branch name, instead of empty buttons ([#25](https://github.com/ottopuslabs/otto-gui/issues/25))

## 0.3.0

### New

- Otto speaks Turkish: the app follows the language chosen in macOS, with English as the base. Git's own words (commit, branch, merge, stash…) stay as they are ([#23](https://github.com/ottopuslabs/otto-gui/issues/23))
- Select several files with ⇧-click, ⌘-click or ⌘A, then stage, unstage, stash or discard them together with Space, ⌫ or the right-click menu ([#14](https://github.com/ottopuslabs/otto-gui/issues/14))
- Collapse a merged branch in the history to a single line: click its line or arrow to open it again, or use View ▸ Collapse Linear Branches and Expand All. Kept per repository ([#20](https://github.com/ottopuslabs/otto-gui/issues/20))
- Otto tells you when a new version is out: a quiet notice in the toolbar with What's New, the update command for Homebrew or the download page, and Skip This Version. Otto ▸ Check for Updates… asks at any time; Settings turns the daily check off ([#13](https://github.com/ottopuslabs/otto-gui/issues/13))

### Better

- "Uncommitted changes" sits on the checked-out branch and names it, even when other branches have newer commits ([#16](https://github.com/ottopuslabs/otto-gui/issues/16))
- The commit graph stays in its column: many parallel branches are drawn closer together instead of running over the commit messages, and the column is as wide as the rows on screen need ([#17](https://github.com/ottopuslabs/otto-gui/issues/17), [#20](https://github.com/ottopuslabs/otto-gui/issues/20))
- Smoother in large repositories: typing a search, stepping through files and holding ↓ in the history redraw only what changed ([#15](https://github.com/ottopuslabs/otto-gui/issues/15))
- The branch list fades out above the profile button instead of running under it ([#18](https://github.com/ottopuslabs/otto-gui/issues/18))
- With the sidebar hidden, the repository button in the toolbar shows the repository's name ([#21](https://github.com/ottopuslabs/otto-gui/issues/21))
- The install steps explain how to open Otto the first time, until releases are notarized ([#22](https://github.com/ottopuslabs/otto-gui/issues/22))

### Fixed

- The AI commit message fills in Summary and Description again, and says why when it can't ([#19](https://github.com/ottopuslabs/otto-gui/issues/19))
- Stepping through two commits whose first file looked alike no longer kept the earlier diff on screen ([#15](https://github.com/ottopuslabs/otto-gui/issues/15))

## 0.2.0

### New

- Branches with a "/" in their name sit in folders in the sidebar: `feature/login` under `feature`, for local branches, remotes and tags. Which folders are closed is remembered per repository, and a checkout opens the folders around the branch ([#12](https://github.com/ottopuslabs/otto-gui/issues/12))
- A field above the branches filters branches, stashes and tags by name (⌥⌘F) ([#12](https://github.com/ottopuslabs/otto-gui/issues/12))
- Rename a branch from its right-click menu, on the remote too if you want (⌥⌘Z undoes a local rename) ([#11](https://github.com/ottopuslabs/otto-gui/issues/11))
- Delete branches on the remote, alone or together with the local one ([#11](https://github.com/ottopuslabs/otto-gui/issues/11))

### Faster

- The history of a large repository opens about four times faster the first time, and the next pages no longer start over ([#2](https://github.com/ottopuslabs/otto-gui/issues/2))
- A refresh reads everything at once, and only what can have changed; hundreds of changes in a row, from an agent or a rebase, no longer pile up ([#3](https://github.com/ottopuslabs/otto-gui/issues/3))
- The changed files and their line counts show sooner after a click on Stage ([#5](https://github.com/ottopuslabs/otto-gui/issues/5))
- Searching commits is about two to four times faster and stops as soon as you type on ([#4](https://github.com/ottopuslabs/otto-gui/issues/4))

### Fixed

- Shallow clones (`git clone --depth`) open ([#2](https://github.com/ottopuslabs/otto-gui/issues/2))
- A stash dropped in a terminal disappears from the sidebar right away ([#3](https://github.com/ottopuslabs/otto-gui/issues/3))
- A deleted file now refreshes the window when the repository was opened through a symbolic link ([#9](https://github.com/ottopuslabs/otto-gui/issues/9))
- Undo works for a conflict in which one side deleted the file ([#9](https://github.com/ottopuslabs/otto-gui/issues/9))
- A worktree that can't be added no longer leaves its new branch behind ([#9](https://github.com/ottopuslabs/otto-gui/issues/9))

### Under the hood

- A benchmark on a repository with 76,000 commits ([#1](https://github.com/ottopuslabs/otto-gui/issues/1))
- The first tests of the app itself ([#7](https://github.com/ottopuslabs/otto-gui/issues/7)), and test coverage of the core measured on every change ([#8](https://github.com/ottopuslabs/otto-gui/issues/8))

## 0.1.1

The first stable release of Otto (0.1.0 was out as a release candidate only), a fast, native Git client for the Mac, made for working alongside AI coding agents.

### Review changes

- **One screen:** the history with its commit graph; below or beside it the working tree, or the selected commit with its message, files and diff
- **Walk the changes with ↑ and ↓**, through a file and on to the next one. F7 / ⇧F7 and the arrows above the diff do the same; ⌥↑ / ⌥↓ in the file list skip to the next file
- **Unified or split diffs** in colour, with the changed words marked, line wrapping, and line numbers that stay in place when you scroll sideways
- **Double-click a commit** to fill the window with its full change; Esc goes back
- **Live:** the window follows the repository while an agent works in it, and leaves git-ignored files out

### Stage and commit

- Stage, unstage and discard files, hunks or single lines
- Commit with a summary and a description (⌘↩), or amend; hooks and signing run as configured
- A message you started is kept while you look at commits or other repositories
- **Stashes** (⇧⌘S): set everything or one file aside, see what is in each stash, then pop, apply or delete it

### AI, with the account you already have

- **Commit messages** (⌥⌘G) from the staged changes, in your repository's style
- **Conflicts:** a proposal for each one, with its reasons and how sure it is. You look at every file before it is staged
- Runs through your installed Claude Code or Codex CLI. There is no API key to enter, and Otto never reads a token
- Files with secrets are never sent. `.ottoignore` adds your own, and AI can be turned off per repository

### History and branches

- History of all branches, local branches only, or the current branch
- **Search** (⌘F) by hash, author, message or branch; `sha:` `author:` `msg:` `branch:` narrow it
- **Right-click a commit** to cherry-pick it (or several), reset the branch to it, or start a branch there; right-click one of its files to apply only that change, or to restore the file
- Local and remote branches and tags: check out, create, delete. Drag a branch onto another to merge or rebase
- Fetch, pull and push (force with lease)
- Merge and rebase with a view for conflicts, each with both sides and an editable result

### Room for mistakes

- **Undo** (⌥⌘Z) for everything but push and fetch, discarded changes included
- **Checkpoints** (⇧⌘K) of the working tree, to take before letting an agent loose
- **Worktrees:** a separate checkout per task, each in its own window or tab

### Made to fit

- The history above the files and diff, or in a column beside them; light and dark
- Add a repository by folder, by address, or from the ones found on your Mac
- Open files in the editor you choose, also a different one per repository
- Your git name, email and remotes, for all repositories or only this one

Needs macOS 14 or later, on Apple silicon or Intel. This build isn't notarized yet: open it once, then choose **System Settings → Privacy & Security → Open Anyway**. Homebrew does that for you.

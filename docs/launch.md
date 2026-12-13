# Launch Helyx through Helyx Code

Proposal for a developer preview. The audience, scope, dates relative to launch, and targets below are recommendations. The [interactive concept](features/helyx-launch-demo.html) uses sample data. It makes no model calls.

## The bet

A developer likes the work an agent does but keeps asking for the same follow-up. Today they paste a prompt, switch tools, or write a script. Give them a way to turn one of those requests into a permanent part of the tool they already have open.

**Helyx** is the framework for building software that developers can change by asking. **Helyx Code** is the first product. It lets developers run coding agents and inspect their changes. **Inky** is the agent inside a product that helps its owner change how it works. Give Inky a face and a shortcut. Keep one install, one help system, and one product name in the dock.

Start with developers on macOS who already use a coding agent and regularly review its diffs. Recruit people who can show a prompt or script they reuse. The second audience is developers who want to build their own product with this capability. Let them see Code work before asking them to learn Elixir.

The test is whether someone uses their new feature again on a different piece of work. A successful first generation alone tells us very little.

## Start with one missing button

> Add a Second opinion button to Changes. Have another model look for missing tests in this diff. Only run it when I click.

1. A developer opens a diff in Code. The coding agent has changed a retry limit. The developer opens Inky without leaving the diff.
2. Inky names its target, **Helyx Code on this server**. It previews a new button and explains what clicking it will send, to which model, and when it can cost money.
3. The developer selects **Keep button**. The button appears in Changes. The repository under review has no new files.
4. The developer selects **Second opinion**. A fresh reviewer receives the selected diff and review instructions. It can report findings. It has no file, shell, network tool, or approval access. The sample finding asks for a boundary test.
5. Open a different thread. The button is still there. Ask Inky to focus on compatibility instead. Undo that revision. The first button returns.

This is a useful feature even for a developer who never builds a Helyx product. It also tests whether the agent understood *which software* it should change.

**Proof beyond a preset.** Before describing Inky as able to edit product code, record a second, unscripted request. For example, add a rule that marks a review when a database migration changes without a matching test. Show a product source diff, a new test, a passing run, the result on two fixtures, and a rollback. Let a pilot choose the rule. If only the button works, describe the release as custom review actions. Keep the broader claim for the next release.

## What to build, in order

| Order | Deliverable | Exit test |
| --- | --- | --- |
| 1 | Finish the local path in [onboarding #991](https://github.com/yakshaverdev/helyx/issues/991). Detect or start the server, check a provider, choose a folder and show the permission mode. Offer a sample diff. | A new Mac user reaches a real diff without private setup advice. Missing credentials lead to a specific next step. |
| 2 | Add a persistent **Ask Inky** command to the shell. Show the active product, server and attached context. Resume the same conversation after restart. | Switch projects and reopen Inky. It knows the current selection, keeps the conversation, and never silently switches the product it edits. |
| 3 | Ship a Code-owned review action. First render it by hand. Then have Inky author the same inspectable definition from a request. | Create two different actions without adding a new component for each. Use them on another diff. Edit, disable, undo and remove them. |
| 4 | Connect the developer's product repo to the product agent. Stage and test a real product change. Add recovery outside product code. | Pass the unscripted rule test above. Reject a stale proposal. Recover from a broken change with the provider offline. |
| 5 | Package a reproducible macOS preview, a sample project, recovery instructions and a short recording. | A second developer repeats the demo from a clean install using only public instructions. |

Do steps 1 and 3 by hand first. A feature nobody wants to run twice is a poor reason to build a general system for generating it. The [Inky build brief](features/inky-preview.md) describes the two levels of change.

Keep mobile pairing, character animation, autonomous monitoring, multiple-user installs, public extension distribution and additional OS launches outside the first promise. Keep current features available. Do not require a second provider for setup. Offer another configured model or a fresh review with the same model. Label the choice accurately.

## One site, two paths

Use one Helyx site. Lead with the product someone can try. The first screen should answer what changes, who changes it, and what remains afterward.

| Page | Copy and evidence | Main action |
| --- | --- | --- |
| `/` | **Software you can change by asking.** Start with Helyx Code. Ask Inky for the review button you keep wishing you had. Keep it for the next diff. | Try the interactive demo |
| `/code` | **A workspace for your coding agents.** Show a real thread, a diff and a review. List the tested Mac versions, provider requirements, data sent, costs, installation and removal. | Get the Mac preview once verified |
| `/build` | **Build a product that can change.** Start with a clean checkout. Show the product manifest, one tool, one view and a change made from inside the product. Include the tested version and source. | Run the starter |
| `/showcase` | **Built with Helyx.** Show the original request, before and after, and who built it. | Open the example or submit one |
| `/docs` | Installation, provider setup, what Inky can change, undo, safe mode and known limits. | Solve the current setup or recovery step |

During pilot recruitment, use **Try the demo** with a link to the pilot instructions. Publish a download only after testing the exact release. Keep the sample usable without an account or API key. Give builders a direct path from the demo to the source of that exact change. Avoid a second site for Inky.

## Showcase the change

Start with one honest case study for Code. Give it a permanent link. After a review action proves useful, let its author export a small example with the action definition and a sample diff. Strip identifiers, paths, provider credentials and private content. Show the export for review. The owner chooses whether to publish it.

Use two sections. **Made in Code** holds reusable actions such as a missing-test check and a compatibility review. **Built with Helyx** holds independent products with a named maintainer. An action does not count as a product.

| Candidate | Request to demonstrate | What a second product proves |
| --- | --- | --- |
| Personal CRM, first candidate | “Show people I promised to contact this week. Put overdue promises first.” | Inky can add a view over persistent domain records. Use fictional contacts. |
| Reading inbox, next candidate | “Every Friday, group unread papers by topic and make a reading list.” | A product can own a recurring task and its output. Show how to stop it. |

These are ideas. List a product as **In development** only after a maintainer supplies a working recording or repository and agrees to be listed. Mark it **Available** after someone else can run it. Start the gallery as an editorial list. A submission needs a maintainer, product link, original request, short recording, tested version, install steps, data requirements and permission to publish. Check the example on sample data. Show a last-tested date. Remove broken links or mark the entry archived.

Invite three builders to make one small product each. Offer a working session and a featured case study. Ask them to bring a real recurring task. When the first independent product works, publish its story as the second launch.

## Distribution and cost

Offer the developer preview as a self-hosted build. Let participants use their own provider accounts. State that a model request can incur charges. Test the primary path with one named provider and model before listing it as supported. Track setup failures separately for people who only have a CLI subscription. A working CLI login does not establish that the reviewer can run without tools.

Defer paid plans during the pilot. Ask repeat users what they would pay to delegate, such as keeping a server online, upgrades or backups. Test demand for managed hosting only after a user can run the same workflow without us.

## Launch sequence

Advance on evidence. The timing below is a proposed cadence once a working build exists.

- **Private pilot, weeks 1–2.** The maintainer recruits ten developers directly. Observe the first five installs. Ask each person for their last repeated review instruction before showing the example. Let the next five use the written guide. Follow up after seven days. Fix setup failures before adding options.
- **Preview preparation, week 3.** The release owner tests the Mac package and recovery path. The demo owner records the real workflow and tests the sample locally. The docs owner repeats the steps with a clean account. One person can own all three roles.
- **Launch day.** Publish the tagged release, site, quickstart, limitations and known-good previous build together. Post the short clip for coding-agent users. Share a technical walkthrough of the product boundary and recovery with the Elixir community. Use Show HN when a reader can try it immediately. Keep one public feedback thread. Assign someone to reproduce setup failures that day.
- **Days 1–7.** Answer installation problems first. Publish one user-requested action with permission. Repeat the retention check. Pause distribution for unintended edits, unexpected data disclosure or failed recovery. Restore the prior build and document the cause before resuming.
- **Days 8–30.** Publish the independent product walkthrough if ready. If developers use Code but seldom change it, interview them about repeated tasks. If they keep features but cannot build another product, fix the starter and docs before promoting the framework.

### Recording plan

| Time | On screen |
| --- | --- |
| 0–5 s | Open Changes. “I ask for this review on every diff.” |
| 5–15 s | Ask Inky for the button. Keep the active project visible. |
| 15–25 s | Show the proposed change, the data it uses and the selected model. Keep it. |
| 25–40 s | Click the new button. Show the boundary test the reviewer suggests. |
| 40–50 s | Switch to another thread. The same action is available. |
| 50–60 s | Undo the change. End with the demo link. |

Use a real run for the public clip. Mark cuts for model wait time. Keep an uncut version for builders.

### Outreach drafts

**Pilot invitation.** “What do you keep asking your coding agent to check? I am testing Helyx Code on Mac. Bring one repeated instruction and a diff you can share. I want to see if you can turn that instruction into a button you use again.”

**Release post, once verified.** “I kept asking for a second review after every change. So I asked Inky to add a button to Helyx Code. It checks the current diff for missing tests. The button stays for the next project. Here is the demo and the code behind it.”

**Builder invitation.** “What small tool do you maintain for yourself? Bring one change that you wish you could make from inside it. We will build that change together and write up how it works.”

## Decide whether to widen the preview

Use a voluntary pilot log. Record counts and elapsed times with consent. Do not collect prompts, source, diffs, or provider keys. Use the original ten recruits as the denominator. Record anyone who drops out.

| Proposed test | Go criterion | If it fails |
| --- | --- | --- |
| First use | 8 of 10 install and run a review within 15 minutes without help | Fix the first failed step. |
| Ownership | 6 of 10 keep an action based on their own request | Improve the preview or choose a more common task. |
| Repeat use | 5 of 10 use their action on a different diff on a later day within one week | Revisit the use case before expanding scope. |
| Recovery | All scripted failure cases pass. No unresolved wrong-target writes, data leaks or loss of work. | Block release and fix recovery. |
| Framework | One independent builder changes a second product and another person reproduces it | Keep the public pitch centered on Code. |

Track idle model calls, calls per change, cost per completed review when available, and failed retries. Ask what participants would miss if the button disappeared. Publish observed counts with the sample size. These thresholds are decisions for a small pilot, not forecasts.

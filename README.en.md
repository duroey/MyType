# MyType

[简体中文](README.md) · [Releases](https://github.com/duroey/MyType/releases) · [Builds and updates](docs/releases.md) · [Project notes](https://duroey.github.io/mytype/) · [About the author](https://duroey.github.io/)

**MyType is the dictation app I use every day on my Mac. I also use it to find work I left open, hand a task to another agent, and get back to the window where the work is happening.**

## Why start with dictation?

Sometimes I have the outline of an idea and I can talk my way through the rest in a few sentences. Put a keyboard in front of me and I start editing the first line. By the time I’m happy with it, I’ve forgotten what I was going to say next.

I wanted to get the whole thought out while it was still there, in the editor or chat window I was already using. The words should land at the cursor. I could decide later whether to clean them up, rewrite them, or translate them. MyType was originally built on [Type4Me](https://github.com/joewongjc/type4me).

## Why am I still hunting for the right window?

Once I started working with several coding agents every day, I kept running into a different problem. Take a request like this one.

> Find yesterday’s Antigravity task. It looked idle, but the command was still running in the background.

Even with a perfect transcript, I had to remember which client, project, and conversation held yesterday’s investigation. Pick the wrong one and I’d have to explain everything again. That’s how a few unusual features found their way into a dictation app.

### The same sentence can be text or a request

While writing this README, I want the sentence above typed exactly as I said it. When I’m working on the bug, I want yesterday’s conversation on screen. The words are identical. That’s why there are separate shortcuts for dictation and agent requests. With the second one, I can describe the work, review matching sessions, and open the original conversation. I can also start a new task.

### I want to see what the agent did

I can ask one agent to investigate and pass the context to another to make a fix. When it tells me the fix is ready, I often want to see the diff or the exact command it ran. Another summary still leaves me looking for the evidence.

That led to session handoff and a shared inbox. I can see which tasks in Codex, Claude Code, and Antigravity are still running or need my attention, then jump straight back to the original session. **I can walk away while the work runs and step back in when I need to.**

### Why would a dictation app need a camera?

With push-to-talk, releasing a key is a clear signal that I’m done. When both hands are busy demonstrating something, volume alone tells the app very little. Someone nearby might be talking. I might just be pausing to think.

That’s why I built optional focus dictation. MyType uses facial cues, lip movement, and audio together to decide when I’m speaking. Regular keyboard-triggered dictation still works independently. I can choose local or cloud recognition and configure text processing separately.

## Where I want to take this

Some things are much easier to show. If I’m teaching someone to reconcile two spreadsheets, I might point at the screen, say “leave this column out,” select a few rows, and explain why. The transcript alone won’t tell you which column I meant.

I want MyType to hear me and see two views at once. A camera facing me can help establish who I’m addressing and where I’m looking. The screen or a first-person view gives meaning to “this column” or “that other window.” I’d like to walk through a task once, explain my decisions as I go, and turn that demonstration into a procedure someone else or an agent can follow with one click.

**Full duplex matters to me because I change my mind while the work is running.** The calculation starts and I say, “Wait, I picked the wrong sheet. Use the one on the right.” The front end should hear the correction immediately, follow my new point of reference, and stop or redirect the job. I should still be able to open the working session and take over.

Focus dictation, session search, handoff, the shared inbox, and an experimental MiniCPM-o duplex call are in the project today. Connecting both video inputs, live corrections, and one-click procedure generation is still work ahead.

[Read the longer vision](https://github.com/duroey/duroey/blob/main/THESIS.md) · [Report an issue](https://github.com/duroey/MyType/issues)

## Installation and updates

MyType targets Apple Silicon Macs running macOS 14 or later. Distribution builds will appear on [MyType Releases](https://github.com/duroey/MyType/releases). Older installations need one full upgrade to a build with the new updater. After that, check for updates in the menu bar or Settings → About. MyType prefers a matching delta when available.

[License](LICENSE) · [Third-party notices](Type4Me/Resources/THIRD_PARTY_LICENSES.txt)

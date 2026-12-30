# Lookout for Mac

A task manager for macOS that remembers. See what is using your Mac now, and
what was using it an hour ago or last Tuesday.

![Lookout](docs/screenshot.png)

(The apps and numbers in the pictures are made up.)

The feature set is modelled on [Argus](https://github.com/Ray-lea/Argus), a
task manager for Windows. Lookout is a separate, native Mac app written from
scratch in Swift; it shares no code or artwork with Argus.

## Features

**Processes**
- CPU, memory, disk, network, GPU and power for each app, with its helpers
  counted in. Arrange by app, tree, list, user, or as blocks sized by use.
- Quit, force quit, quit an app with everything it started, slow it down,
  pause it, or change its priority. Rules can slow an app down every time it
  starts.
- Labels for apps that look like they are leaking memory, or are paused or
  slowed.
- Look Inside: open files, threads, loaded code and the command line.
- Find by Window (⇧⌘F): click a window to see which app it belongs to.
- What's Using a File (⌘O): drop a file, folder or disk on the window to see
  what has it open.
- Pin apps, add notes, and choose columns by right-clicking the headings.

**Performance**
- Live graphs, with each core, disk and network connection separately, plus
  temperature, power and battery health.

**History**

![History](docs/history.png)

- One reading a minute, kept for 30 days unless you choose otherwise. Drag
  over a graph to see which apps were busiest then.
- Show several graphs together, zoom in, or pick dates. Gaps say why they are
  there, such as "Asleep".
- Watch Closely records one app every few seconds.

**Ports and Startup**
- Every open port and connection with the app behind it. Search with
  `port:3000`, `pid:`, `name:`, `state:`, `kind:` or `ip:`.
- What starts by itself, with switches to turn it off, plus login items and
  background services.

**Everywhere else**
- A menu bar readout, an optional small floating window, and ⌃⌥⎋ to show or
  hide Lookout from any app.
- Optional: let Claude read your Mac's history to answer questions such as
  "why was my Mac slow yesterday?". It is off by default and can only look.

## What you need

- A Mac with Apple silicon and macOS Tahoe (26) or later.
  - Tested on a MacBook Air (13-inch, M4, 2025) with macOS Tahoe 26.6.2.

## Setup

1. Get `Lookout.zip` from the Releases page, unzip it and drag Lookout into
   Applications.
2. The app isn't notarized by Apple, so macOS may say it can't be opened or
   is damaged. To allow it, run this once in Terminal:

       xattr -dr com.apple.quarantine /Applications/Lookout.app

3. Open Lookout. It needs no special permissions. To record all the time, turn
   on **Open at login** on the History page.

## Good to know

- CPU use is a share of the whole Mac. Activity Monitor counts one core as
  100%, so its numbers are higher.
- Lookout records only while it is running. Closing the window is fine;
  quitting stops the recording.
- Everything stays on your Mac. There is no account and no tracking. If you
  turn on Claude's access, what it reads becomes part of your chat with Claude.
- macOS doesn't share some numbers for its own processes, such as disk use.
  Those show as –.
- Temperature, chip power and "Not responding" rely on parts of macOS that
  Apple doesn't document, so an update to macOS could make them disappear.
- Your password is asked for only when macOS needs it, for example to quit
  another user's process or raise a priority.
- Choosing which cores an app uses and cutting a single connection aren't
  possible on a Mac.

Lookout is an independent project. It isn't made or endorsed by Apple,
Anthropic or the makers of Argus.

## Building from source

Needs Apple's Command Line Tools:

    xcode-select --install
    ./build.sh

`build.sh` compiles `Sources/`, draws the icon from `icon.swift`, signs the
app (with your Apple Development certificate if you have one), runs a
self-test and copies the app to `/Applications/Lookout.app`. Add
`--no-install` to stop before the copy.

## License

MIT

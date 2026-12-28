# How QuietCast was built

**Short version: the code was written by an AI coding agent, directed and
tested by one developer.** This page says how, what checked the agent's work,
and where it went wrong, because "made with AI" deserves more than a footnote.

## Who did what

- **The agent:** [Claude Code](https://claude.com/claude-code), Anthropic's
  coding agent, running Claude Opus models. It wrote the code, the tests and
  most of the documentation. Every commit in the project's history carries a
  `Co-Authored-By: Claude` line.
- **The developer** (Jacob Eells, Quietly Useful): decided what the app is and
  is not, made the product and design decisions, ran it day to day on a real
  iPhone, Apple Watch and car against the developer's own servers, and
  reported back what turned up, often as a screenshot, a log or a TestFlight report.

QuietCast started in August 2026 as an RSS podcast player and was rebuilt as a
client for self-hosted servers. None of the RSS app remains.

## What kept the agent honest

An agent writes plausible code fast. The work here was mostly in catching the
plausible code that was wrong.

**Standing rules, written down when something broke.**
[CLAUDE.md](../CLAUDE.md) is the file the agent reads at the start of every
session. Almost every rule in it exists because of a real fault, and says
which. For example: a closure created on the main actor and called by a system
framework from its own thread crashed the app the moment a car asked for a
cover picture; a queue of downloads kept in memory stopped when the phone
locked; signing in to the same server again silently detached gigabytes of
downloads.

**A test for every fix, seen failing first.** More than 1,700 tests. The rule is
that a regression test is run against the unfixed code and must fail there,
because several early "regression tests" passed against the bug they were
written for. Where timing is the bug, tests play real audio files through a
real `AVQueuePlayer` and talk to a real TLS server inside the test process,
rather than mocks that decide the answer.

**Looking at the app, not just the code.** A UI test target signs in to the
public Navidrome and Audiobookshelf demo servers and photographs every screen,
on iOS 27 and on iOS 26.0, in English and in other languages, at the largest
accessibility text sizes and in dark mode. Its first run found seven faults that
had passed every unit test. A second set of UI tests types the App Review instructions
into a fresh install and fails if the reviewer could not reach content.

**Audits, then fixes with evidence.** Before submission the code went through
line-by-line passes for App Store rejection risks, accessibility, security (see
[SECURITY.md](../SECURITY.md)) and behaviour against hostile servers. Each
finding was recorded with its evidence, its fix, its commit and how the fix was
verified, including the ones the tests cannot prove and a device must.

**Measuring the real thing.** Several wrong diagnoses were made from reading
the code and corrected by querying the real server or the real device instead.
The standing instruction is to check the outside world before writing down a
cause.

## Where it went wrong

Openly, because that is the useful part. The full list is in
[CLAUDE.md](../CLAUDE.md); the shape of it:

- **Green tests, broken app.** The serious bugs all shipped past a passing
  suite: downloads that saved an error page as audio, a Library tab empty over a
  full library, music stopping after the second track, a crash on every
  background launch that never happens in the foreground or the Simulator.
- **Confident fixes that were not the cause.** A layout bug in the mini player
  took four rounds with the developer, one of them a visible regression,
  before the real mechanism was understood.
- **"Fixed" when half fixed.** A finding named two places; one was changed and
  the item closed.

Each became a rule, a test, or both.

## What is not in this repository

The agent also worked from internal documents (a long state-of-the-app record,
bug history, audits, App Store material) and a tool for driving the Simulator.
They are working notes, not documentation, and are not published. The security
findings are summarised in [SECURITY.md](../SECURITY.md), the architecture in
[ARCHITECTURE.md](ARCHITECTURE.md), and the rules the agent works by are
[CLAUDE.md](../CLAUDE.md) in full.

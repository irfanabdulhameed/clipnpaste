# Clipnpaste privacy policy

Owner: Irfan Abdul Hameed. Last updated: 15 December 2026.

Read it on the web: https://irfanabdulhameed.vercel.app/clipnpaste/privacy/

## In short

Clipnpaste keeps a history of what you copy, so you can paste it again. That history stays on your Mac. There is no account, no sync and no analytics. The only time Clipnpaste goes online is to check for, and download, its own updates from GitHub.

## What Clipnpaste stores, and where

Everything is stored on your Mac, in `~/Library/Application Support/Clipnpaste` (a database file and image files). Clipnpaste stores:

- The text and images you copy.
- When you copied each one, and which app it came from.
- Your settings, in your Mac's normal app preferences.

What you copy can be private, so Clipnpaste gives you control:

- It skips password managers by default, and any app you add to the ignore list.
- It skips copies that an app marks as secret or temporary, such as one-time passwords.
- You choose how many clips to keep, how much space images can use, and after how many days clips are cleared automatically.
- Copies from your iPhone or iPad (Universal Clipboard) can be switched off.

## What leaves your Mac, and to whom

Clipnpaste goes online for one thing only: its own updates. It talks to **GitHub**, which hosts Clipnpaste's downloads. It checks for a new version, and if **Update automatically** is on (it is on by default), it downloads and installs it. You can turn this off in Settings, About.

Like any web request, this shows GitHub your IP address and Clipnpaste's version number. It sends nothing about you or your clips. GitHub's own privacy policy applies to what it does with its logs.

## What Clipnpaste never does

Clipnpaste has no account, no sync, no telemetry and no analytics. It has no ads. It does not sell or share your data, and it never uploads your clips.

## Permissions Clipnpaste asks for, and why

- **Accessibility.** Clipnpaste uses it to press Command and V for you in the app you are using, so a clip is pasted where your cursor is. It does not use it to read what is on your screen.
- **Open at login** (optional). Only if you switch it on.

## How to delete your data

- In Clipnpaste, open Settings, then Privacy, then **Clear history**. This removes every clip and image.
- Or quit Clipnpaste and delete the folder `~/Library/Application Support/Clipnpaste`.
- To remove the settings too, run `defaults delete com.irfanabdulhameed.clipnpaste` in Terminal.

## Changes to this policy

If this policy changes, the new version will be on this page with a new date at the top.

## Contact

Open an issue at [github.com/irfanabdulhameed/clipnpaste/issues](https://github.com/irfanabdulhameed/clipnpaste/issues). Please don't paste anything private into a public issue. Say you want to talk privately, and we will find a way.

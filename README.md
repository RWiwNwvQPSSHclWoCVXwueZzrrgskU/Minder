# Minder

**A file manager for your Mac that checks every copy, with a sidebar you can lock so nothing gets dragged out by accident.**

- **Two folders at once:** side by side or as tabs, and you can save the layouts you use most.
- **Checked copies:** every file is read back and compared with the original. If a copy is interrupted, it carries on with only what's missing.
- **Compare and sync:** see what's different between two folders, then choose what to copy. Save the ones you do often.
- **Name checks:** finds file names a drive won't accept before you copy to it, and helps you fix them.
- **Tidying up:** find duplicate files, see what's using your disk space, and rename lots of files at once.
- **Safe by design:** you can undo copies, moves and renames, and replaced files go to the Bin.

Needs macOS 13 or later, on Apple Silicon or Intel. Free and open source.

## Build

    cd path/to/Minder
    bash build.sh install

If it says the command line tools are missing, run `xcode-select --install` first. That runs the tests, builds the app and puts it in Applications. `bash build.sh` on its own only builds and opens it.

`bash build.sh test` runs Minder's logic tests, then Copy Done's self-test using two temporary disk images.

## Permissions

macOS asks before Minder reads Desktop, Documents, Downloads and external drives. The Bin needs System Settings > Privacy & Security > Full Disk Access. Rebuilding changes the app's signature, so macOS may ask again.

## The lock

It starts locked. Change it with the padlock at the bottom of the sidebar or Option-Command-L.

| | Locked | Unlocked |
|---|---|---|
| Drag an item out | No, the drag never starts | Removes it from the sidebar |
| Reorder, add or remove favourites | No | Yes |
| Hide or show locations | No | Yes |
| Click to open, eject a drive | Yes | Yes |
| Drop files onto a sidebar folder | Yes, the files go into that folder | Yes |

**View > Customise Sidebar** lists everything that can appear. Untick a location to hide it, or right-click it in the sidebar. Hiding a drive only affects the sidebar: it stays connected and still works everywhere else.

Sidebar rows never carry the real folder, so dragging one can't move the folder itself, even unlocked.

## Panes and tabs

The active pane has a coloured strip along the top. Sidebar clicks, menus and search act on it.

| | |
|---|---|
| Switch pane or tab | Tab |
| One pane, two panes, two tabs | Option-Command-1, 2, 3 |
| Copy / move selection to the other pane | F5 / F6 |
| Open selected folder in the other pane | Option-Command-O |

The three icons in the toolbar do the same. The view buttons change the active pane. **Reset View**, the curved arrow beside them, goes back to two lists side by side, and keeps your folders open. With **Two Tabs** both folders stay open but you see one at a time, across the full width. Click a tab to switch, drop files on it to put them in its folder, or click its **x** to keep only the other folder. Everything that works between panes works between tabs.

Dragging follows Finder: moves within a drive, copies between drives. Hold Option to copy, Command to move.

## Copying

Copies use the engine from [Copy Done](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/CopyDone) 1.4.

- Every file is read back and compared with its original, then both sides are counted again.
- The Copies window (Option-Command-0) opens if a copy takes more than a second. The result stays there until you dismiss it.
- It shows whether it is copying (step 1 of 2) or checking (step 2 of 2), with a timer. The total time stays with the result.
- **Queue copies** runs one at a time. The rest wait their turn, and so does one you continue.
- Continue makes sure it has the same drives as before, not others with the same names.
- Stop works partway through a file. Continue copies only what's missing, even after a crash or restart.
- **Save checksums** stores a SHA-256 list beside the copy. **Check a Copy** checks against it later. If the setting was off, **Save Checksums Now** on a finished copy lists it as it is at that moment.
- **Copy to Several Drives** (File menu, or right-click) copies the same things to every drive you tick, at the top level. Any questions come first, then the copies run one after another, each checked. It turns on **Queue copies**.
- Moving within a drive is instant. Moving to another drive makes a checked copy, then puts the originals in the Bin, so space on the first drive is freed once you empty it.
- If a drive can’t confirm that it has stored a copy, nothing is replaced and no originals go to the Bin.
- If Minder is cut off during the last step of a move or replacement, it asks you to check both folders instead of guessing what was done.

## Checking names

Built from [Name Fixer](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/DriveNameFixer) 1.2.

- Before copying to an exFAT, FAT or NTFS drive, Minder checks the names for characters the drive doesn't allow, clashes, and names or paths that are too long. If it finds any, choose **Review Names**, **Copy Anyway** or **Cancel**.
- Reviewing renames the **originals**, one at a time, and only when you click **Approve Rename**. **Undo Last Rename** steps back while the window is open, and asks first if the last one was in a different folder. **Copy Now** then starts the copy.
- Renaming can break links in apps that remember where files are, such as Rekordbox.
- **File > Check Names** checks the selection, or the whole folder, at any time. **File > Check Names Before Copying** turns the automatic check on or off.
- Each rename is recorded in `~/Library/Logs/NameFixer.log`.

## Saved layouts and syncs

Use the **Saved** menu, or the star in the toolbar.

- A **layout** opens a pair of folders as panes or tabs, with the views you had.
- A **sync** opens a comparison of two folders. Nothing is copied until you've seen the list and clicked Copy. It can offer itself when its drive is connected and Minder is open.
- Drives are recognised by their built-in ID, so a renamed drive still works and a different drive with the same name isn't mistaken for it.
- **Manage Saved** renames, deletes, and shows when each sync last had nothing left to copy.

## Renaming many items

Select several and press Return. Find and replace, add text, or number them in the order they're listed. Every new name is shown first, extensions stay the same, and it won't start while any name is a problem. If one rename fails, the rest are put back. Command-Z undoes it.

Renaming can break links in apps that remember where files are, such as Rekordbox.

## Tools menu

**Compare Panes** (Option-Command-K) lists what differs between the two open folders.

- Choose left to right, right to left, or newer files both ways, then tick what to copy. Items that would replace a newer file start unticked.
- It compares size and date. **Compare contents** reads every file instead, which is slower but catches everything.
- Copies are checked like any other. Versions being updated go to the Bin afterwards. Extra files are left alone: it never deletes to make the two sides match.
- Apps and libraries count as one item, and are updated whole. Quit the app that uses a library before copying it.

**Find Duplicates** finds files with identical contents in the selected folders or the open one.

- Nothing is ticked until you choose, and one copy in every set always stays.
- Each file is compared again, byte for byte, just before it goes to the Bin.
- It doesn't look inside apps and libraries, and skips files that are only in the cloud. On a Mac-formatted drive, some copies share space, so removing them may free less than shown.

**Disk Space** shows what takes up the most room. Double-click a folder to look inside. It counts what each file really occupies. macOS snapshots and folders Minder can't read aren't included, so turn on Full Disk Access for a fuller picture.

## Safety

- Replace keeps the old item until the new copy has been checked, then moves it to the Bin.
- **Put Back** (right-click something in the Bin) returns it to the folder it came from. If something with that name is there now, it asks. It knows about anything Minder 1.4 or later moved to the Bin, and asks where to put the rest.
- Command-Z undoes copy, move, rename, new folder, Move to Bin and Put Back. There is no redo.
- Delete Immediately and Empty Bin are permanent, and ask first.

## Not included

- Smart Folders, the iCloud "Shared" list, network browsing.
- Dropping attachments straight from apps such as Mail that send a promise instead of a file.
- The desktop and other apps' Open and Save windows. Those stay with Finder and macOS.

## Licence

`Sources/CopyDone` comes from Copy Done and `Sources/NameFixer` from Name Fixer, both under the GNU GPL v3. The licence is in each folder.

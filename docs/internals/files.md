# Files: reference

The rules for copies and cuts are in `src/ui/browser/CLAUDE.md`; here is one of them in full.

## A cut whose target's disk refused something deletes nothing any more

A cut syncs its copies, compares them and deletes the sources. When the disk refuses a write, that
comparison proves nothing: Linux tells of it once, to the first who asks, and goes on showing the
good text from memory. exFAT and FAT do so with their folders, a file server with everything, and
every disk while a program has the file mapped. A Retry that compared again said "done" and deleted
sources whose copies were not on the disk.

So nothing is compared then. The first word of it (`CrossCopy.refuse`) goes into the record of the
job before anybody is told why it failed, and that job deletes no source any more, also after a
restart of the daemon. It does not go by a rename or by moving names either.

- **What counts**: a write, sync or `mkdir` that ends with an I/O error, here or at the daemon of
  the other computer (`unsynced` in the reply to a `rename` or `mkdir`); a write that took less
  than it was given; a copy that is not the text that was sent, while the source stayed as it was.
  Not a name that cannot be, nor an own disk that says at once that it is full or read-only: those
  hide nothing, and Retry finishes the cut. A mount says "full" for anything, so there it counts.
- **Retry** finishes the copying by the same rules as for any other cut, also for names that are
  taken: a merge replaces files of the names it has. Then the job fails, each time it is tried,
  with the words "The disk refused a write, so the originals were kept. Check the disk and the
  copies, then delete the originals yourself." and how many files had been moved before that.
- **In the record** (`fsjournal.Refused`) the step and the source are inside `refused`, and `save`
  leaves them blank where they were. Every version before this one ignores the field, finds a cut
  without a source and refuses it ("move recovery record has no source identity"); a higher
  `version` would have hidden the record from them, and Retry would have begun a new cut. `zig
  build test-skew` tries it with the old daemons.
- **Who syncs**: from 20 files on the descriptor of the disk that was open before the first write.
  Fewer are synced one by one, through the descriptor that wrote the file (`WriteFlags.keep`, held
  by the daemon for that client until the `fsync`): opened anew it would not be told what another
  program has heard already. `syncfs` is no way out for a few files, since it waits for everything
  that anybody wrote to that disk.

Still open:

- A new cut onto the same names is another job. It knows nothing of the old one, and compares.
- The daemon is killed between the refused write and its own sync: no record has it. If another
  program heard of the error in between and has the copy mapped, or it was a folder on exFAT or
  FAT, Retry takes the copy for good.
- exFAT, 20 files or more, already at the first attempt: the texts arrive, only the names are
  refused, and another program syncs the disk first. Linux keeps that error for the first who asks,
  so the sync of the job says that all is well.
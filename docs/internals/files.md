# Files: reference

The rules for copies and cuts are in `src/ui/browser/CLAUDE.md`; here are two of them in full.

## A step of a copy between computers is never waited for alone

Copying a file takes some ten steps at the other computer (write, times, sync, digest, rights,
name, two looks), and each answer takes as long as the network does. Waiting for each made a folder
of 42 files of 40 kB take 12 s at 15 ms, two thirds of it for the network, where `tar` takes 0.4.

- **Files of up to 1 MiB in a folder that this attempt made** go up to 64 at a time
  (`CrossCopy.startSmall`, `turnSmall`). Each takes the steps of `copyFile` in the same order: its
  text and what follows from it are sent together, and only when the digests agree its rights and
  its name. It counts as copied after the answer to that. Everything else (a name that may be
  taken, a file that is there in part, one of two names that a disk may take for one) goes through
  `copyFile`, one by one, after what was on its way.
- **A lost connection** takes along what was asked over it. `redoSmall` gives those files to
  `copyFile`, which looks at what became of each. `begun` counts files that are on their way, so
  `readBack` compares them, and a sync is asked for only when none is on its way.
- **A refusal is not tried again**: after one the disk may show a good text from memory. It ends the
  copy with the words and the marks (`refuse`) of `copyFile`. A cut that has each file synced by
  itself sends the next one only when the last has its name, so a disk that refuses loses one.
  Before a copy ends or begins anew, `hearSmall` reads what the disk said to the others on their
  way: it says so once, and another file may have failed first, for a harmless reason.
- **Looks are asked ahead** (`foresee`) where several follow each other and nothing is changed in
  between: the folders above the target, the check of the whole copy, the last look before the
  name. What `look` finds asked it takes, the rest is dropped. Once the source of a cut is put
  aside nothing is asked ahead any more: each file is looked at just before it is deleted.
- **`Fs.tell` is for a step whose failure was ignored already**: rights and times. The daemon serves
  one connection in the order of its questions, so whatever follows finds it done.
- **A daemon without `fs_settle`** (0.2.6 and older) gets 16 at a time, and is asked for the text of
  a file of up to 256 KiB again instead of for its digest, since it writes a record of each such job
  to its disk. It still syncs twice for each file.
- **Files copied one by one, each a job of its own**: a job that is known to be small lets the next
  copy to that computer begin (`xferqueue.Slot.shares`), up to four at once. It says so only once it
  is connected, so there are never two logins at the same time. Not for a cut: two at once could
  hear of each other's refused write.

`smoke-fs` counts the round trips over a bridge that holds every answer back (`slowBridge`).

Still one by one: the folders of a tree (one round trip for each, and one for the listing at the
end), the sources that a cut deletes, and files that are continued or merged.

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
  Not a name that the disk cannot have (`:` on exFAT) or a folder that nobody may change, nor an
  own disk that says at once that it is full or read-only: those hide nothing, and Retry finishes
  the cut. A mount says "full" for anything, so there it counts.
- **Names that got lost**: exFAT tells only the first who syncs that it could not write a folder,
  and that may be another program. The names still open then, but a listing does not have them. So
  on a disk without a journal every folder of the copy is listed once after the last sync
  (`CrossCopy.listed`), before anything is deleted. A name that is missing twice counts if
  it still opens. One that does not was renamed or deleted by somebody: its source stays, and the
  rest moves. A name that is there in other letters only is the same if it is the same file. A
  folder that cannot be listed stops the cut. Not on a network mount: there the listing of the
  folder that a single file goes to can take longer than the cut.
- **The old text comes back**: a file that is replaced is written as `<name>.skpart` and renamed.
  When the disk refused that rename it has both names again, the old text under `<name>`, while the
  kernel goes on opening the new one. So that listing also asks for the parts. One that is there
  and leads to the same file as `<name>` means that the disk refused the rename. That can be asked
  once: after a look at the part exFAT looks for `<name>` anew and finds the old text.
- **Only names are read** (`CrossCopy.namesIn`; from another computer with `only` of the op `list`),
  and a file is looked at only when its name is missing or its part is there. exFAT and FAT search
  the whole folder for each file that is not in memory: a look at each of 10,000 took 10 to 19 s,
  for a cut of one file into them. A daemon that does not know `only` still does that.
- **Retry** finishes the copying by the same rules as for any other cut, also for names that are
  taken: a merge replaces files of the names it has. Then the job fails, each time it is tried,
  with words that say so, how many files had been moved before that, and that the disk has to be
  unmounted and mounted again before the copies are looked at. Until then they come from memory:
  on exFAT 26 of 26 looked right, and none was there after a new mount.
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
- exFAT behind a network mount can lose names without a word, as above, and so it can on a computer
  whose sketerm is 0.2.6 or older: that does not say what kind of disk it has.
- The disk with sketerm's own records is full, so that the record cannot say it: the daemon knows
  it for as long as it runs. After a restart that job is an ordinary cut.
- Of more than 1024 jobs that ended and were seen the oldest records are dropped, those with a
  refused write last. A Retry after that is a new cut.
- More than 1024 refused cuts in one paste that merges: the first ones lose their mark like that.
- NTFS can have two names that differ only in case. They are told apart by their file numbers, but
  no cut was ever tried on a real one whose writes are refused.
- A target that is a mount point itself is not listed.

## What leaves the list of transfers

The list shows two things: the jobs that this window started, which are forgotten with the window,
and the records in `file-transfers.d`, which are not. "Clear Finished" and the X of an entry forget
the record and nothing else: no file is touched, and the job stays in the journal of its daemon.

- **What is over goes**: done, canceled and failed. `cancel_requested` in the record of a failed one
  means nothing any more. Before 0.2.8 every drag to another program whose files could not be
  fetched wrote that, since whoever asked for the files let go of the transfer once more
  (`dragout.failFetch`), and nothing took such an entry off. `Service.cancel` leaves a transfer
  that failed alone now.
- **What is not over stays**: a transfer that is still being stopped has a source to give its name
  back, or a hidden folder to remove.
- **One whose daemon has yet to hear that its end was seen** (`ack_job`) is `retired`: no window
  shows it, and the record goes when that computer answers, however long it is away.
- **What only the entry says** (`transfer.Owed`) stays when "Clear Finished" takes the others: a
  file that may still have a hidden name, originals that the user has to delete himself, and an edit
  or a finished download that did not get to where it belongs. Its own X takes it off at once and
  says it once more. For a cut it is read from the words of the daemon, which are all that older records
  have; they are constants in `Owed`, and the daemon writes them from there.
- A window says why something is still in the list, below the heading of the popover and of the
  Transfer Center and in the status line. A record that cannot be written is such a reason: after a
  restart the entry would be back.
- The browser asks for its download again (`downloads.forgetDelivery`) when the entry of a delivery
  that failed is gone. A delivery without a record counts as arrived, and then the only copy goes.

Still open:

- What a failed copy left at its target for a Retry (`<name>.skpart`, `.sketerm-copy-…`) stays there
  when its entry goes, and nothing says so.
- Once the entry of a refused cut is gone, the same cut is a new job, as said above.

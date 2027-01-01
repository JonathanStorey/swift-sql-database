# swift-sql-database tests

`MainActorTests` is an app's own code as Xcode sets it up, main-actor isolated by default: plain structs, related, saved and
fetched. That it compiles is most of the test, so nothing in it may say `nonisolated`, `Sendable` or `@MainActor`.

Every other test is in the `DatabaseTests` target, in four folders:

- `DatabaseTests/Units`: Unit suites, one subject each, on hand-built rows and single databases. They run on every `swift test`.
- `DatabaseTests/Scenarios`: Stories of devices syncing through a test server, each named as a sentence. They run on every `swift test`, and are timed with `BENCHMARK=1`.
- `DatabaseTests/Benchmarks`: Timed and memory measurements, compared in CI with the base branch on the same machine. They run only when asked: see [Environment](#environment).
- `DatabaseTests/Support`: Samples and SQLite helpers for tests.

```sh
swift test                                                             # both targets: units and scenarios, debug
BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Benchmarks
BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter Scenarios
BENCHMARK_MEMORY=1 swift test -c release -Xswiftc -enable-testing --filter streamingSaveMemory
```

CI runs all four on Linux, the last three on one release build.

An app that Xcode builds for release can crash where no other build does, as its linker merges functions that are the same. Run the tests
so on a Mac before a release. The two skipped read the messages of traps, which an optimized build leaves out:

```sh
swift test -c release -Xswiftc -enable-testing -Xlinker -deduplicate --skip TrapTests --skip twoTypesOfOneNameCannotBeStored
```

## Environment

- `BENCHMARK=1`: Turns on the benchmark suites, and replays every scenario many times to time it.
- `BENCHMARK_MEMORY=1`: Turns on the save memory benchmark. Run it alone: peak memory never goes down within a process.
- `BENCHMARK_RECORD=<path>`: Writes every measurement of the run, merged into what `<path>` holds, to `<path>`.
- `BENCHMARK_BASELINE=<path>`: Compares every measurement with the one recorded in `<path>`. Without it, measurements print without a comparison.
- `BENCHMARK_ACCEPT=1`: Prints regressions without failing. CI always sets it: its comparison only reports.

## Benchmarks and the comparison with the base branch

CI gives each run a different machine. Two runs of one commit differed by up to 2.7× on single-row file saves and 2× on
merges, so no time is comparable with a time from another run, and no baseline is committed. Instead, CI measures the
base branch and this branch one after the other on one machine:

1. The base branch's library is built with this branch's `Tests` folder.
2. The base and this branch run in turn, twice each: base, this branch, base, this branch. Each run records into its
   side's file with `BENCHMARK_RECORD`, which keeps every measurement's best.
3. This branch's last run compares its best with the base's best, from `BENCHMARK_BASELINE=/tmp/base.json`.

Each time is also divided by a reference measured in the same process, `JSONDecoder` decoding `Person`, which cancels
the machine slowing down between the two runs. Memory figures are compared in bytes. If this branch's tests cannot
build against the base library (an API the tests use changed), the base step leaves no file, and this branch's
measurements print without a comparison.

`Benchmark.check(_:nanoseconds:tolerance:)` and `Benchmark.check(_:bytes:tolerance:)` print one line per measurement:

```
BENCHMARK Person JSONBDecoder: 1917 ns, 0.39× reference, baseline 0.38× reference, +3%
```

In a release build a measurement worse than the base by more than its tolerance records an issue, so the run fails. A
debug build prints and passes. Unchanged code compared this way on a shared machine still moved single measurements
by up to 63%, so tolerances catch large regressions only: 50% unless the code names another, file writes 80%, the
second fetch that builds an index 100%. A change of a few percent,
such as an encoder 20% slower, needs a quiet machine and the printed numbers. On CI's shared runners identical code moved
by up to 110%, so CI only prints the comparison and never fails on it; speed is judged on a quiet machine.

The save memory benchmark has its own absolute limit and runs on this branch only.

To compare two commits locally:

```sh
git stash; BENCHMARK=1 BENCHMARK_RECORD=/tmp/base.json swift test -c release -Xswiftc -enable-testing --filter Benchmarks; git stash pop
BENCHMARK=1 BENCHMARK_BASELINE=/tmp/base.json swift test -c release -Xswiftc -enable-testing --filter Benchmarks
```

### Benchmarks (`Benchmarks/Benchmarks.swift`)

- `integerArray`: `Int64` array encode and decode, per integer.
- `person`, `order`, `everything`, `profile`: `JSONBEncoder` and `JSONBDecoder` on four sample types, from a flat record to a large nested profile.
- `syncPerson`: Per row: server JSON to JSONB, a download received, a download saved, fetching pending uploads.
- `learnPerson`: On 10,000 rows, what a context that knows the type does in every save and sync: looking for merges that wait, and writing them, per row. And a download of a new or the same version, one transaction each.
- `syncNotes`: Each step of a sync, per note: open a database, first use of a type, insert, ask for the uploads, server save, confirm, download, first read, fetch every row.
- `savePerson`: Context insert (first touch with and without a stored row, again with the draft kept), fetch through a draft and from the container, save new, save edits, insert and save one at a time, a save that changes nothing. Each in memory and on a file.
- `listPerson`: On a 10,000-row file: translating a predicate, filtering and sorting per row (with and without 50 drafts), the first page of 50 (also after a commit and with drafts), a page by name scanning and through its index, its second fetch and the commit that builds its index, a lookup by name, an indexed count, and a single-row save with and without the page's index.
- `insertPeople`: 1,000 rows inserted in one call against one call each: new, over stored rows, and again over their drafts.
- `countPeople`: Among 20,000 rows in a file, indexed: counts of everyone and by an equality, a range, a rare and a common `||` and a text search, a fetch by the rare `||`, and a sorted page by each, each with 0, 1, 100 and 5,000 drafts.
- `readPeople`: What reads every one of 20,000 rows, a text search, its count, everyone and a page by a sort with no index, with no index and beside one that serves none of it.
- `overheads`: An empty transaction, and making a key from a String, Int or UUID id.
- `uuidKeys`: SQLite alone, UUID keys as text against 16 bytes. Printed for reference, not guarded.

### Other benchmark files

- `MergeBenchmarks.swift`: A three-way merge per document: an edit, a reinsert, unknown fields, arrays of 10, 100 and 1,000 identified elements, nested containers, and resolving a mixed-schema server merge.
- `SaveMemoryBenchmarks.swift`: `streamingSaveMemory`: 2,500 downloaded notes of 100 KiB (about 250 MB) staged in a context and saved to a file. The peak resident memory may grow by less than a tenth of the payload during the save, and its growth is printed. A save that buffers the page again fails.
- `ReferenceBenchmarks.swift`: What a `@Reference` and a `@References` cost. `holdingReferences`: insert, fetch by id and list, per value, of a type with none, one, one with `from:`, and three. `insertingLinked(isTogether:)`: 1,000 values with an author, inserted in one call or one each, and saved. `pairing(count:)`: relate, fetch and replace from either side of a pair. `linking(count:)`: relate, save, fetch, replace, and delete with and without relationships, in memory with 100, 10,000 and 100,000 of them, which should cost the same. `listing(size:)`: `@References` of 10, 1,000 and 10,000 values, per value: add, save, fetch and count, the lists of many owners read one at a time and together, an owner fetched with its list, and items fetched with and without their owners. `ruling(size:)`: delete a value with 100, 1,000 and 10,000 it cascades to, per value, which should grow far slower than their number, and take out one that many share. `selecting(count:)`: predicates through a relationship, and counts of them, among 1,000 and 20,000 notes, before and after their indexes.
- `ReadingGrid.swift`: Every kind of fetch, 24 conditions in 5 shapes, with no index, another's and its own, with and without drafts. Each is read every way SQLite can: the table, each index, and each way its condition can be written. `everyWayFindsTheSame` runs with every test, on 400 notes, and compares what each way finds. `theQuickestWayIsChosen`, with `BENCHMARK=1`, times them on 20,000 notes, and those that read no relationship on 20,000 of 1.5 KB, and prints each fetch that takes half as long again as the quickest way and 0.1 ms more. It takes about four and a half minutes on Linux, and fails on no time.
- `Benchmarking.swift`: `Benchmark`: the reference, recording, and the comparison.

## Scenarios

Each scenario plays a story with a `TestServer` and one or more `TestDevice`s.

`TestServer` is a `SyncableServer` in memory, written with the public surface alone, as an app's would be: versions as tags, a
change feed with sequence tokens, and an idempotency key kept for each save. A scenario can make it write as another device or
app version, refuse a save, act in the middle of a sync (`whileFetching`, `whileSending`), send small pages, and fail at random
(`faults`, the same each time for a seed). It keeps the files of assets, sends them back with every value, one at a time or not at all
(`files`), and fails a scenario when a value names a file it was never sent. `ColumnServer` keeps the same service's relationships as columns.

A device holds a `Database` in memory or on a file, opened with that server, and the context the app edits in. Its operations are
what an app does: `insert`, `edit`, `delete`, the drafting forms `draft`, `draftEdit`, `save`, and `sync`, `learn` and
`relaunch` (a file is closed and opened again). `sync` is `Database.Context.sync()`. A scenario can also take one step of it at a time,
through the device's `Database.Session`: `pull`, `push`, `upload` and `confirm`. `waiting()` reads what the next sync would send
without handing anything out.

With `BENCHMARK=1`, each scenario is timed as a whole, fresh server and devices included, and compared with the
base branch as `Scenario <name>`. A test with arguments keeps one entry per argument, as `Scenario <name> [seed 7]`.

### Creating
- `aNoteCreatedOnOneDeviceReachesTheOther`
- `aNoteCreatedOnBothDevicesWithOneIDKeepsTheLastToSync`
- `manyNotesCreatedOfflineAllUploadInOneSync`
- `aNoteCreatedAndDeletedBeforeSyncingNeverReachesTheServer`
- `aNoteFromAnotherDeviceArrivesBeforeTheAppEverUsesItsType`

### Editing
- `anEditReachesTheOtherDevice`
- `editsToDifferentFieldsOnTwoDevicesBothSurvive`
- `conflictingEditsKeepTheEditOfTheDeviceThatSyncsLast`
- `likesOnTwoDevicesAddUp`: a counter merged by adding both sides' changes.
- `manyEditsWhileOfflineUploadOnce`
- `aDeviceThatSyncsWithNothingNewSendsNothing`
- `aDeviceThatWasAwayCatchesUpOnManyVersions`
- `anEditMadeWhileAnotherDeviceSyncedTwiceMergesFromTheFirstBase`

### Deleting
- `aDeletionReachesTheOtherDevice`
- `bothDevicesDeletingTheSameNoteSendOneDeletion`
- `anEditAgainstADeletionThatSyncedFirstWaitsForTheAppToRestoreIt`
- `anEditAgainstADeletionThatSyncedFirstCanBeLetGo`
- `aDeletionAgainstAnEditThatSyncedFirstWins`
- `aNoteDeletedAndCreatedAgainReachesTheOtherDevice`
- `aNoteCreatedAndDeletedElsewhereBeforeThisDeviceSyncedNeverAppears`

### Drafting
- `aDraftReachesTheServerOnlyAfterSaving`
- `aNoteDraftedAndDeletedBeforeSavingNeverReachesTheServer`
- `aDraftedEditKeepsAChangeThatArrivedBeforeSaving`
- `aDraftShowsBothChangesOnlyAfterSave`
- `aValueHeldBeforeADownloadSavesOnlyItsOwnChanges`
- `likesDraftedOnTwoDevicesAddUp`
- `aDraftedDeletionOfANoteEditedElsewhereDeletesIt`
- `aDraftedEditOfANoteDeletedElsewhereIsRestoredOnSave`
- `aRefreshedDraftShowsBothChangesBeforeSave`
- `aRefreshedDraftKeepsAFieldOnlyTheNewerAppKnows`
- `manyDraftsSaveInOneTransaction`

### Uploading
- `anEditDuringAnUploadIsSentNext`
- `aDeletionDuringAnUploadIsSentNext`
- `aStaleUploadMeetsAConflictAndMergesOnTheNextSync`
- `itsOwnUploadComingBackChangesNothing`
- `theSameChangesDeliveredTwiceChangeNothing`
- `anUploadWhoseAnswerWasLostSettlesOnTheNextPull`
- `pendingRowsUploadInBatches`
- `aRefusedNoteWaitsUntilTheAppChangesIt`
- `anAnswerConfirmsOnlyWhatWasSent`
- `aRepeatedAnswerKeepsALaterEdit`
- `theServersVersionOfAnUploadKeepsALaterEdit`
- `anAnswerLostBeforeARelaunchSettlesWithoutResending`: on a file.
- `aDeletionDuringTheFirstUploadStaysDeleted`
- `anUndoDuringAnUploadIsSentNext`
- `aLateAnswerDoesNotUndoANewerPull`
- `aRefusalOfAnOldEditDoesNotBlockTheCorrectedOne`
- `answersArrivingInReverseKeepTheLastAcceptedVersion`: an upload sent again, both answers in reverse.
- `equalLikesOnTwoDevicesBothCount`
- `aLikeAfterALostAnswerCountsOnce`
- `aLikeAfterALostAnswerAndARelaunchCountsOnce`: on a file.
- `aNewerVersionOverALostAnswerMergesFromWhatWasSent`: another device builds on a like whose answer was lost here.
- `aConflictAnsweredAfterAPullMergesWithThatVersion`: a version pulled while the upload's conflict answer is held.

### Versions (older and newer app versions sharing the server)
- `aNewerVersionsFieldIsKeptWhenThisVersionEditsTheNote`
- `aNewerVersionsChangeToAFieldThisVersionLacksMergesWithAnEditHere`
- `aNoteThisVersionCannotReadIsLeftAloneUntilItCan`
- `aServersOwnSpellingOfTheJSONSettles`
- `aServersReorderedFieldsAreNotAnEditHere`
- `aFieldAddedWhileADraftWasHeldSurvivesTwoSaves`

### Launching
- `aMergeThatArrivedBeforeTheTypeWasUsedSettlesAtLaunch`
- `aLaunchWithNothingChangedFindsEveryNoteSettled`
- `aRelaunchFromTheFileKeepsWhatWasSavedAndDropsDrafts`
- `aRecordThatIsNotJSONHoldsUpNothing`

### Reading
- `aReadDuringASyncSeesOnlyWhatWasCommitted`
- `aBackgroundDownloadAndTheAppsEditsBothLand`
- `aDraftMadeDuringASyncKeepsTheSyncsChangesOnSave`

### Listing
- `aListShowsDraftsOverTheLatestSync`
- `aListShownTwiceReadsThroughAnIndexAfterTheNextSave`
- `notesImportedTogetherMergeWithChangesElsewhere`: `insert(_ values:)` offline, over notes edited and deleted elsewhere.
- `everyListAndCountIsWhatSwiftSelects(seed:)`: three devices import, edit, delete, save, sync and relaunch at random, and after each step ten predicates, `||`, `!=` and nested ones among them, list, page and count what Swift selects.
- `aSecondTypeSyncsBesideNotes`: `Chore`, a second synced type.

### Linking (`LinkedBook` refers to a `LinkedAuthor` through `@Reference`)
- `aLinkReachesTheOtherDevice`: and neither value is sent.
- `aRemovedLinkIsRemovedOnTheOtherDevice`
- `aLinkAndAnEditOfTheSameBookBothSurvive`
- `twoDevicesLinkingOneBookAgreeOnTheLast`: and clearing it does not bring the other back.
- `deletingTheAuthorThatWonLeavesNone`
- `aLinkAddedWhileAnotherDeviceRemovedTheOldOneStays`
- `anAuthorGivenAgainOutlivesItsRemovalElsewhere(removalFirst:)`
- `deletingAnAuthorClearsItOnEveryDevice`
- `anAuthorDeletedWhileTheBookMovedToAnotherKeepsTheMove`
- `aBookByAnAuthorDeletedElsewhereHasNone(deletionFirst:)`
- `aLinkThatArrivesBeforeItsValuesWaitsForThem`
- `linksSurviveARelaunch`: on a file.
- `onePassportGivenToTwoPeopleGoesToTheLast`: a `LinkedPerson` and a `LinkedPassport` pair with `from:`, linked from either side. Both sides show the same everywhere, and deleting the winner leaves none.
- `devicesPairingAtRandomConverge(seed:)`: three devices pair, part, delete and sync at random from either side, then agree.
- `aRelationshipMergesInALaunchThatMadeNone`: one removed here and made again elsewhere, in a launch that has changed no relationship.
- `predicatesSelectWhatFetchesShow(seed:)`: three devices change and sync at random, and every predicate through a relationship, `||` included, selects what its fetch shows, saved or not.
- `devicesLinkingAtRandomConverge(seed:)`: three devices link, clear, delete and sync at random, then agree.

### Linking lists (`LinkedShelf` and `LinkedFilm`, one to many, and `LinkedFilm` and `LinkedGenre`, many to many, through `@References`)
- `whatTwoDevicesAddToOneListAllStays`
- `aValueAddedAgainOutlivesItsRemovalElsewhere(removalFirst:)`
- `aRemovalAndAnAdditionToOneListBothHold`
- `filmsImportedTogetherArriveWithTheirLists`: 30 films inserted in one call with their shelves and genres, then again, which sends nothing.
- `oneFilmPutOnTwoShelvesIsOnTheLast`
- `aListLeavesOutValuesNotHereYet`
- `devicesFillingListsAtRandomConverge(seed:)`: three devices fill, move, empty, delete and sync at random from every side, then agree on every list and its order.

### Delete rules (`RuledAuthor` cascades to `RuledBook`, which has `RuledTag`s that go as orphans)

- `aDeletionAndAllItTakesReachesTheOtherDevice`: and the other device runs no rule and sends nothing.
- `aBookGivenToADeletedAuthorStays(phoneFirst:)`: written elsewhere meanwhile, it stays with no author.
- `aBookMovedElsewhereGoesWithItsDeletion(phoneFirst:)`: the rule deleted the book itself, whichever device syncs first.
- `aBookMovedBeforeTheDeletionStays`: the move had arrived, so the author no longer had it.
- `aTagUsedWhileItWasAnOrphanGoes(phoneFirst:)`: and leaves no relationship to nothing.
- `aBookEditedElsewhereWaitsForTheApp(phoneFirst:)`: an edit against a rule's deletion waits as any does.
- `anAuthorKeptHasTheirBooks(phoneFirst:isKept:)`: a deletion in doubt gives the relationships back if the app keeps the author, and not one it took away before.
- `aBookGivenAwayMeanwhileDoesNotComeBack(phoneFirst:)`: it stays with its new author.
- `devicesDeletingAtRandomConverge(seed:isReliable:)`: three devices relate, move, edit, delete, resolve and sync at random, then agree, also over a network that fails, in small pages, with apps that quit.

### Interrupting (something happens in the middle of a sync)
- `aDownloadCutShortContinuesWhereItStopped`
- `whatIsSavedDuringASyncGoesWithIt`
- `aConflictIsMergedWithinOneSync`
- `answersLostWithTheAppCountOnce`
- `aBookDeletedBeforeItsAnswerTakesItsRelationships`
- `aServerThatLostItsDataIsFilledAgain`
- `devicesSyncingAtOnceCountEveryLike`: four devices on files, each in a task of its own.
- `anAppThatNeverWaitsForItsSyncsLosesNothing`: an app that edits without a pause while its syncs run.

### Quarantining (a record whose JSON names another id, or cannot be read)
- `aRecordNamingAnotherIDIsQuarantinedUntilCorrected(isKnownFirst:)`
- `aRecordNamingAnotherIDNeverMergesIntoAnEditHere`
- `aRecordNamingAnotherIDIsNeverReadUnderTheWrongID`
- `anUnreadableRecordDoesNotStarveAPage`

### Sharing a file (an app and its extension, two `Database`s on one file)
- `anExtensionsSaveAndTheAppsSaveBothLand`
- `aDownloadByTheExtensionCannotStrandTheAppsMerge`

### Keeping files (`@Asset`, on one device)
- `aFileIsCopiedWhenItsValueIsSaved`
- `aDatabaseMovesWithItsFiles`
- `eachValueHasItsOwnCopy`
- `aFailedCopyLeavesTheDraftReadyToRetry`: a disk error throws, and nothing is saved.
- `aMissingFileKeepsTheOneBeforeAndSavesTheRest`
- `savingTheValueAgainAcceptsThatItsFileIsGone`: which clears the failure and lets it upload.
- `aFolderOrALinkToNothingIsAMissingFile`
- `aFileKeepsItsExtension`: and so does the one written in its place.
- `aFileKeptWithoutItsExtensionStillOpens`: as a database from before files kept them.
- `twoContextsDrawingAtOnceKeepBoth`
- `twoFilesThatDoNotMergeKeepTheLaterSave`
- `aDrawingFromTheServerMergesWithOneMadeHere`
- `aPageMadeOnTwoDevicesKeepsBothDrawings`
- `twoFirstDrawingsOnOnePageBothStay`
- `anOldCopyDoesNotBringBackAFileThatIsGone`
- `aPredicateFindsTheValuesWithAFile`
- `aFileThatHasNotArrivedMergesByName`: files compare without being read.
- `anUnsavedFileStaysThroughASaveFromElsewhere`
- `aFileGoesOnceNoVersionNamesIt`
- `whatAnUnfinishedSaveLeftGoesAndNothingElse`: an app that ends at each step of a save.
- `aLaunchDuringAnotherProcesssSaveOpensWithoutWaiting`
- `forgettingTheServerLetsGoOfItsFiles`
- `aDatabaseInMemoryRemovesItsFiles`
- `noFileIsLostOrLeftOver(seed:)`: two contexts, a server and launches at random, some files missing: every file a version names is there with the right bytes, and none is left over.

### Sending files (`@Asset`, through the server)
- `aFileReachesTheOtherDevice`
- `aFileArrivesBeforeTheAppEverUsesItsType`
- `anEditOfTheTitleSendsNoFile`
- `aRemovedFileIsRemovedElsewhere`
- `aFileWhoseAnswerWasLostIsNotLost`
- `aFileReplacedDuringItsUploadIsSentNext`: and the one on its way is kept until it is answered.
- `aServerThatLostItsDataGetsEveryFileAgain`
- `aFileReachesTheOtherDeviceWithItsExtension`: though a download has none.
- `textWrittenOnTwoDevicesMerges`: a `Mergeable` type merges in a file, and a plain `String` is replaced.
- `drawingsMadeOnTwoDevicesMerge`
- `ofTwoPhotosTheDeviceThatSyncsLastKeepsItsOwn`: without waiting for a file that does not merge.
- `aFileThatDidNotArriveIsMissingUntilItDoes`
- `aPageWithAMissingFileCanBeEdited`
- `aDrawingWaitsForTheOneItMergesWith`
- `theAppCanEditWhileADrawingWaits(givingUp:)`: what is saved meanwhile merges too, and letting go of the drawing ends the wait.
- `aDraftWaitsForTheDrawingItMergesWith(isEditedBefore:)`
- `aDraftSavedDuringAnUploadWaitsForTheDrawingItMergesWith`
- `aFileTheAppLostStaysMissingThroughADownload`
- `aFileLostDuringAnUploadStaysMissingThroughItsAnswer`
- `aFileIsNamedForTheBytesThatCame`
- `onlyTheLastVersionsFilesAreKept`
- `everyStrokeSurvivesAFailingNetwork(seed:)`: three devices draw and save at random while files come late or not at all: every stroke ends on every device, and no file is left over.

### At volume (1,000 values, on files)
- `aThousandNotesReachASecondDeviceOnFiles`: one save, upload and download of 1,000 notes.
- `aThousandLinkedFilmsReachASecondDeviceOnFiles`: 1,000 films with 3,000 relationships, inserted in one call.
- `theFirstPageAfterAThousandWaitingMergesShowsThemMerged`: 1,000 merges waiting on a type not used yet, settled in memory by the first page and on disk by the next save or sync.

### Converging (seeded random operations, then settling until quiet)
Random operations on two or three devices (insert, edit, delete, sync, pull, push, drafts, held answers delivered
later or in reverse, relaunch, a newer app saving a field this one lacks), then rounds of syncing until nothing changes, compared with the server.

- `independentEditsSurviveRandomSyncs(seed:)`: each device owns a field, and every published value is checked.
- `threeDevicesMakingRandomChangesToFiveNotesConverge`
- `twoDevicesFightingOverOneNoteConverge`
- `threeDevicesWithFilesConverge`: on files, so relaunch closes and opens each file.
- `likesAreNeverLostOrDoubled(seed:)`: every like made on any device is counted once on the server, with equal likes, lost, late and repeated answers.
- `likesFromOneDeviceAreCountedExactly(seed:)`: the same oracle with one device, on a file, answers held and reversed.
- `aFieldOnlyTheNewerAppKnowsSurvivesRandomSyncs(seed:)`: a field written by a newer app version survives every random sync, and its last value wins.


## Unit suites (`Units`)

- `AssetTests`: `@Asset` alone: what it reads and writes for each type of content, its errors, how it is encoded, its schema, and its merge.
- `CachePressureTests`: Kept statements stay bounded when predicates spell their own values, such as a dictionary key, and results stay right.
- `ContextTests`: Context insert, delete, fetch, rollback, `failure(of:id:)`, `failures(of:)` and `hasChanges`.
- `ConnectionTests`: Opening, closing, keys and ids, typed fetch, insert and delete on a connection.
- `DraftIsolationTests`: A held draft against changes from other contexts: reads, counts, deletions and the checkout.
- `IndexLatencyTests`: Results do not change while an automatic index is wanted and after a commit builds it.
- `IndexRecoveryTests`: Failed index work is retried by the next commit, and another process's writer delays neither a fetch nor a commit.
- `InsertTests`: Rows and the Swift and Foundation types apps commonly store, stored whole.
- `JSONBDecoderTests`, `JSONBEncoderTests`: The JSONB coders, checked against SQLite's own reading of each blob.
- `JSONBIntegrityTests`: Integer widths and boundaries, fractions and overflow, containers and coder misuse, against SQLite.
- `ListFetchTests`: List fetch against a second context and Swift's own `Predicate.evaluate` and `sorted(using:)`.
- `MergePreservationTests`: Fields this app does not model survive edits, reorders, reopenings and server merges.
- `MergingTests`: `Row.status` and `Row.merging(_:using:in:)` on hand-built rows.
- `WaitingSaveTests`: a save while another connection or thread saves.
- `MergingGuideTests`: every result [Merging changes](../Documentation/Merging.md) names, by two contexts that edit one note.
- `RandomFetchTests`: Random conditions, sorts and limits between random edits, saves and rollbacks, as `Predicate.evaluate` and `sorted(using:)` give them, with a check that every way of reading the container was taken. Then a page that gives up its walk for the table: past values it cannot read, and when another context saves between its two reads.
- `PredicateTests`, `PredicateParityTests`, `ValueTypePredicateTests`: Predicates and sorts run by SQLite, each checked against Swift.
- `PreservationOptimizationTests`: Reordered keys and identities do not count as edits.
- `ReadingTests`: A context's read-only view of the last commit.
- `LearningTests`: What a context learned of a type, applied to the merges that waited for it, also after a failed commit.
- `MainContextTests`: What a save from any context does to the main one: its drafts merge.
- `CheckedRowsTests`: What a save or a sync keeps of whether a type reads each stored value, so that a count leaves out the others and decodes nothing.
- `OtherProcessTests`: One file opened twice, as an app and its extension do. Each is told exactly what the other saved, also when saves cross, more were made than the file keeps, or random ones of both mix.
- `SaveObservationTests`: Who is told of a save, a sync and a rollback, in every context: what reads a value that changed, and no other. Random changes in three contexts and from a server check that no read of any kind misses one.
- `EditObservationTests`: Who is told of what before any save, in that context: of an edit, only what read the value by its id or through a relationship, and of a value or relationship more or less, lists and counts too. Also `hasChanges`, a save that fails and a rollback.
- `ViewTests`: On macOS, SwiftUI views and a property wrapper that read the main context from the environment.
- `RecordTests`, in `DatabaseUITests`: On macOS, `@Record` in real views: what it shows, also of its relationships, writes and ignores.
- `DeleteRuleTests`: `deleteRule:`: each rule, what keeps a value, moves within a save, rings, values never saved, types a launch has not used, relationships older than `from:`, what `.cascade` needs, values deleted and inserted again before a save, and random changes against a model.
- `ReferenceTests`: `@Reference`: which value a relationship belongs to, its id, relating, replacing, removing, deletions, ids of every kind, both sides of a pair with `from:`, misuse, and random changes against a model.
- `ReferencesTests`: `@References`: order, removing, one to many and many to many from both sides, counting, reading many values' relationships together, competing relationships, those older than `from:`, a relaunch, a long list, many threads, and random changes against a model.
- `IncludingTests`: `including:`, on a fetch by id, of a list and of a relationship: what each named property reads, drafts and saved values, both sides, what is left out, and equality.
- `LiveTests`: The live values behind `@Record`: what their relationships read, at any depth, whom each reading is told of, and what they do not keep.
- `RelatedPredicateTests`: predicates that read through `@Reference` and `@References`, each against the same test in Swift over the context's own fetches: ids of every kind, both sides, several relationships deep, drafts, waiting merges, pages read in either direction, the indexes they ask for, and what is refused.
- `RefreshTests`: `Context.refresh()`, the merge behind it: each of its rules, held copies, and random refreshes.
- `RowTests`: `Row` built from a value, its id, and its sync states.
- `SaveTests`: `Context.save()`: merging drafts in one transaction, tombstones, waiting merges, and saves that write nothing.
- `SchemasTests`: Inferring a type's schema, and what a context keeps of it.
- `SnapshotRecoveryTests`: A failed snapshot can be retried.
- `StreamingSaveTests`: A server's batch that fails and is saved again, with its token, and many contexts saving at once.
- `UsageTests`: The public surface alone, through a plain `import Database`, as an app uses it.
- `SyncTests`: Downloads, merges waiting on a type, uploads and confirmations, in a server's batches.
- `UploadTests`: The changes a server is given to save, of values and relationships.
- `ServerScenarios`, in `Scenarios`: Databases syncing through a `SyncableServer`, one that keeps relationships as records and one
  that keeps them as columns, written with the public surface alone, one story at a time and at random over a network that fails.
- `UUIDTests`: Reading and writing a `UUID`'s text, against Foundation.

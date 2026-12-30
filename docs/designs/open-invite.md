<!-- COPY BEGIN 6a94af2d [NEEDS HUMAN REVIEW] -->

# Open invite links: what they guarantee, and their limits

An open link invites whoever opens it, without asking for their code first. Two kinds exist: **Send a
Link**, where the first person to open it joins, and **Send a Secure Link**, where nobody joins until
both people have read the same phrase to each other and both have said it matches.

Without a server, a stranger's phone has no way to reach the inviter. So the link names a **drop**: one
iCloud zone in the inviter's own account, which anybody holding the link can write into, for one
invite and at most one day. Everything written there is sealed by the app to one person's identity
key before it leaves the phone. The opener writes a **claim** (a fresh code, signed with a one-time
key only the link carries); the inviter's making device writes an **answer** (today's invite); the
opener writes a **reply** (proof it read the answer, and in a secure link the nonce that fixes the
phrase).

The design the owner read is `open-invite-design.md` in the build notes of the •bullet redesign. He
approved it in two steps: "Yes, doc first", then, after reading it and asking for strict limits on the
iCloud zone, "Build with limits". The guarantees and limits below are that doc's sections 4 and 10, and
are **approved with the doc**. Two more, marked PROPOSED, were added while cutting the work into
tickets and wait on his yes.

Status: being built in three parts. M35 built the values, the seals and the drop's seam with its fake.
M56 built the session on them, and every test named below for M35 and M56 runs under `swift test`
against the in-memory drop. M57 put the drop on iCloud and wrote its live suites, which have not run,
so nothing here has run over iCloud.

<!-- COPY END 6a94af2d -->

<!-- COPY BEGIN 84592da3 [NEEDS HUMAN REVIEW] -->

## The guarantees, approved with the doc ("Build with limits")

Each is a sentence, and beside it the tests that try to break it. A test in a `CarpenterKitTests`
suite runs under `swift test`; a `Live` or `CloudKit` suite needs the rig.

| # | Guarantee | Tests that try to break it |
|---|---|---|
| 1 | **One joiner per link.** At most one person joins through a link, however many open it: only the making device answers, it saves the spent mark before it answers, and later claims get no answer. | `OpenInviteGuaranteeTests.threePeopleOpenOneLinkAndOneJoins`, `aCopiedLinkOpenedTwiceAdmitsOnePerson`, `theInvitersOtherDeviceAnswersNoClaim` (M56) |
| 2 | **Restart safe.** A crash or restart of the making device does not let a second person in: the spent mark, with the claim it was spent on, is stored before the attestation exists, so after a crash only that claim can be answered. (Approved as "leaves the link dead, not open". Answering the same claim after all is PROPOSED 2026-12-29: one dropped connection was costing the link.) | `OpenInviteGuaranteeTests.aRestartAfterTheSpendIsSavedAdmitsNobodyElse`, `anAnswerCutShortIsTriedAgain`, `aRestartAfterIssuingWritesTheSameAnswer`, `aSaveThatFailsAnswersNothing` (M56) |
| 3 | **The plain link is a bearer token.** Whoever opens a Send a Link first joins in place of the intended person; nothing ties it to a person. | `OpenInviteGuaranteeTests.whoeverOpensAPlainLinkFirstJoins` (M56) |
| 4 | **A secure link needs both matches.** Nobody joins through a Send a Secure Link unless both phones showed the same phrase and both people pressed They Match. A mismatch on either side kills the link. | `OpenInviteGuaranteeTests.nobodyJoinsUntilBothPressMatch`, `theOpenerMayMatchFirst`, `bothPhonesShowTheSamePhrase`, `eitherRefusalLeavesTheLinkSpentAndNobodyIn` (M56); `OpenInviteBothAnswerTests` |
| 5 | **The compare cannot be steered.** Somebody who intercepted the link, or swapped its contents, cannot pass the compare: the phrase covers both people's keys and a nonce committed before the inviter signed. They can still burn the link by opening it first. | `OpenInviteValueTests.aReplyWhoseNonceDoesNotOpenTheCommitmentGivesNoPhrase`, `changingAnyFieldOfTheLinkBreaksItsSignature`, `aSecretThatIsNotTheClaimKeysFailsVerification` (M35); `anInterceptorsPhraseIsNotTheIntendedPersons`, `aReplyWithAnotherNonceIsIgnored` (M56) |
| 6 | **Rescind.** After a rescind no new opener can claim, and an opener on an older version who was already answered is stopped if the making device rescinds before their confirmation is relayed. Since 2026-12-30 the answer to a plain link lets the opener in, so there is nothing left to stop ([the decision](../decisions.md#a-plain-open-link-needs-the-inviters-phone-once)). An opener already in is in; removal is the way out. | `OpenInviteGuaranteeTests.afterARescindANewOpenerGetsNothing`, `anAnsweredOpenerIsStoppedIfTheRescindComesBeforeTheirConfirmation`, `anOpenerAlreadyInMakesRescindThrowAlreadyInTheRoom`, `aRescindThatFailsToDeleteTheZoneStillStopsTheOpener`, `aRequestThatLandsAfterARescindIsTakenBack` (M56) |
| 7 | **One day.** Nothing joins through a link after its end: both phones refuse it, the attestation ends at the same moment, and the relay refuses a lapsed attestation. | `OpenInviteValueTests.aLinkPastItsEndIsRefused`, `aLinkClaimingMoreThanADayIsRefused`, `theAttestationLifetimeIsTheLinksEnd` (M35); `nothingJoinsAfterTheEnd`, `aMatchAfterTheEndIsRefused` (M56) |
| 8 | **What the opener learns before joining.** The room's id, the inviter's id, keys and iCloud user record name, the drop's address, the end time and the mode. No list name, no members, no names, no pictures, no content. | `OpenInviteWireTests.theLinkCarriesExactlyTheseKeys`, `theLinkIsUnderTwoThousandCharacters` (M35); `theOpenerLearnsNoNameNoMemberAndNoContent` (M56); `LiveOpenDropContractTests.d9WhatAParticipantSeesOfTheOwner` (M57, not run) |
| 9 | **What members learn about the opener.** The same as for a code invite: a join request and a join confirmation with the opener's id and keys. Nothing records that a link was used. | `OpenInviteGuaranteeTests.membersSeeTheSameEntriesAsForACode` (M56); `LiveOpenDropContractTests` D9 (M57, on two accounts) |
| 10 | **Other people's mail.** Nothing written into a drop can touch a pair space, a packet or another invite: the drop is its own zone, and a claim's proof names its invite. | `OpenInviteValueTests.aClaimForAnotherInviteFailsItsProof`, `aNoteSealedForOneInviteOrKindDoesNotOpenAsAnother`, `OpenDropFakeContractTests.d8NothingInADropReachesThePacketsOrSpaces` (M35); `junkInADropTouchesNoPacketOrSpace`, `aClaimForAnotherLinkIsDeleted` (M56); `CloudKitOpenDropTests.aDropIsNeverAPairSpace` (M57) |
| 11 | **Old flows.** Codes, invites, pair spaces, Tap Swap and their wire formats are unchanged. | `OpenInviteWireTests.anOpenLinkReadsAsNothingThroughTheOldReader`, `codeAndInviteLinksReadExactlyAsBefore`, and the existing `InviteLinkTests` and `TappingPhonesTests` unchanged (M35); `aSyncPacketIsByteForByteWhatItWas` (M56) |
| 12 | **Admission rules hold.** A link never skips the room's access rule, and only a member can make one. | `OpenInviteGuaranteeTests.aLinkInAVotingRoomWaitsForTheVote`, `aRemovedMemberCannotMakeALink`, `aLinkFromSomeoneNoLongerAMemberAdmitsNobody` (M56) |

Two more follow from the owner's rulings on the doc: **links use the app's own scheme, never a web
domain** (`OpenInviteWireTests.theLinkUsesTheSchemeItWasGivenAndNoDomain`, `aWebURLWithHostOpenIsNotRead`),
and **no name is sent before joining** (guarantee 8).

<!-- COPY END 84592da3 -->

<!-- COPY BEGIN fee1c8f2 [NEEDS HUMAN REVIEW] -->

## The limits on the drop, approved with the doc ("Build with limits")

iCloud enforces little here: a share is none, read-only or read-write, and a read-write participant can
change or delete any record in it. So the app enforces these, on the inviter's own devices, which own
the zone and can always delete it.

| # | Limit | Tests that try to break it |
|---|---|---|
| L1 | **One link, one zone, one claim.** The zone is deleted as soon as the first valid claim is answered and that answer is read (for a secure link, once both people have answered; ruled 2026-12-30), at rescind, and at 24 hours, by any device of the inviter, not only the one that made it. | `OpenInviteLimitTests.theZoneGoesOnceTheAnswerIsRead`, `theZoneGoesAtRescind`, `theZoneGoesAtTheEndOnTheMaker`, `theZoneGoesAtTheEndOnADeviceThatNeverSawTheLink`, `theZoneGoesOnceTheOpenerIsIn` (M56); `CloudKitOpenDropTests.aSecondDeviceOnTheAccountDeletesTheDropAndTheFirstFindsItGone` (M57) |
| L2 | **Nothing but sealed notes.** The zone never contains list data, names or pictures. A claim is one record of one type with two fixed fields, at most 16,384 bytes (4,096 before 2026-12-30), with no assets. | `OpenInviteValueTests.theLargestOrdinaryClaimSealsUnderTheCeiling`, `anAnswerAndAReplySealUnderTheCeiling`, `OpenDropFakeContractTests.d4ANoteOverTheCeilingIsRefusedBeforeAnythingIsStored` (M35); `anOrdinaryOpenerWritesOneNote`, `losersDoNotWriteTheirClaimsAgain` (M56); `CloudKitOpenDropTests.aNoteOverTheCeilingIsRefusedBeforeWriting`, `aRecordOfAnotherTypeIsDeletedUnread`, `OpenDropRecordTests.aRecordOfAnotherTypeTripsTheDrop` (M57) |
| L3 | **A sweep on every sync round.** The inviter's device deletes every record that is not a well-formed claim or its own answer. | `OpenInviteLimitTests.everyRoundDeletesWhatIsNotAClaimOrTheMakersAnswer`, `afterTheSpendOnlyTheTakenClaimStays`, `malformedRecordsAreSwept` (M56); `OpenDropFakeContractTests.d6TheOwnerRemovesOnlyTheNotesItNames` (M35), `d11EveryRecordIsReadWhole` (M56) |
| L4 | **A trip wire.** If a sweep finds more than 20 records or more than 262,144 bytes in the zone, the device deletes the zone; the link is dead and the inviter is told to make a new one. | `OpenInviteLimitTests.twentyOneNotesKillTheLink`, `twentyNotesDoNot`, `overTwoHundredFiftySixKilobytesKillsTheLink`, `exactlyTwoHundredFiftySixKilobytesDoesNot`, `aTrippedLinkWithAnAnswerRescindsIt`, `twentyOneMalformedRecordsKillTheLink`, `anExtraFieldCountsTowardTheBytes` (M56) |
| L5 | **Twenty live links per person.** Making another is refused until one ends. | `OpenInviteLimitTests.aLinkPastTheLimitIsRefused`, `aLinkThatEndsFreesItsPlace`, `theCountIsThePersonsAcrossDevices` (M56) |

What is left, as the doc says: the limits run when one of the inviter's devices syncs. Between syncs,
somebody with the link and a modified app can write junk into the inviter's iCloud, or delete another
opener's claim; the next sync removes it. None of it reaches list data.

<!-- COPY END fee1c8f2 -->

<!-- COPY BEGIN 04c3ccc9 [NEEDS HUMAN REVIEW] -->

## Added while cutting the tickets (PROPOSED, waiting on the owner)

**PROPOSED by Claude** — defaults, not constraints.

- **(a) Any device of the inviter can rescind a link,** by deleting its zone, which is in the
  inviter's own iCloud. The making device finds the zone gone on its next round and acts on it: it
  rescinds an attestation it issued that has not been confirmed. Tests:
  `OpenInviteGuaranteeTests.aRescindOnAnotherDeviceIsFoundByTheMaker` (M56),
  `CloudKitOpenDropTests.aSecondDeviceOnTheAccountDeletesTheDropAndTheFirstFindsItGone` (M57).
- **(b) "First" is the first valid claim the making device reads,** in a fixed walk order, saved
  before it answers. iCloud's record times are never consulted. The doc said "the first claim by
  iCloud's record time"; record times are set by a server nobody here controls, two claims seconds
  apart were never measured, and the order only decides which of two link holders wins a race that
  either could win by opening first. Tests:
  `OpenInviteGuaranteeTests.theFirstIsTheFirstTheMakerReadsNotTheEarliestStored`,
  `aClaimArrivingAfterTheSpendIsNeverAnswered` (M56).

<!-- COPY END 04c3ccc9 -->

<!-- COPY BEGIN 0eb1e667 [NEEDS HUMAN REVIEW] -->

## Where the build differs from the doc

The doc's form for five things would have changed what exists, and •bullet builds against this
checkout while it changes. So:

- The doc added cases to `InviteLink.Contents` and `MembershipError`. They are new types instead:
  `InviteLink.readOpen` and `OpenInviteError`. An existing `switch` stays exhaustive.
- The doc added calls to `Mailbox`. They are a second seam, `OpenDropMailbox`, beside it, the way
  `MediaMailbox` is.
- The link drops the doc's `device` field. Only the making device's own state says it made the link,
  and the opener has no use for a device id.
- The reply carries the opener's signature, so nobody else holding the link can write one. Neither
  the answer nor the reply carries the doc's `refused`: the zone is deleted once the answer is read,
  so a refusal would have nowhere to go.
- "First" is the read order, not iCloud's record time (b above).

<!-- COPY END 0eb1e667 -->

<!-- COPY BEGIN a9c33d17 [NEEDS HUMAN REVIEW] -->

## The session, as built (M56)

> **Built, unproven on iCloud.** Everything below runs against the in-memory drop under `swift test`.
> No drop exists in anybody's iCloud until M57.

**The calls.** `AppSession.makeOpenInvite(in:mode:scheme:through:)` makes the drop, issues the link
under the drop's id, saves it as `waiting` and only then returns the link; if issuing or saving fails
it deletes the drop. `takeOpenInvite(from:scheme:through:)` checks the link, joins the drop by reading
it, makes a fresh code, signs and seals the claim, saves it as `claimed` and writes it.
`rescindOpenInvite(_:through:)` deletes the drop from any of the inviter's devices. On the making
device it first saves `rescinded` and takes back an invitation the link issued that has not let anybody
in, both on this device alone, and only then deletes the drop; a delete that fails throws, and the
invitation is already taken back.
`confirmOpenInviteMatch` and `refuseOpenInviteMatch` are the two buttons of a secure link, on either
phone. `openInviteStatus`, `takenOpenInviteStatus`, `openInvites(in:)` and `openInviteLink` are what a
screen reads; the status is worked out from the stored stage and the room's roster each time, never
stored.

**What a round does.** Before what is owed, on a full round only, the making device takes back every
invitation a closed link issued that the room still shows as open: rescinded or tripped, or ended or
refused before the link's end. It does this before any confirmation is relayed, and every round, until
the roster shows the invitation closed; that also covers a join request that lands after a rescind,
or a take-back that failed once. After what is owed, one settle at a time:

1. The making device, for each link it made: a drop that answers `gone` when read, and that it did not
   delete itself, means the link was rescinded elsewhere, and an invitation it issued that has not let
   anybody in is taken back. A drop only missing from the list is read before it is believed gone. Past
   the end, it ends the link and deletes the drop. Once the person is in, it
   deletes the drop.
2. Otherwise it reads the drop, every record in it: one with a field missing, of another type or
   extra comes back with no kind and its whole stored size. More than 20 records or more than 262,144
   bytes, counting every field, trips the link. Then
   the sweep: while waiting, it keeps only well-formed claims (the right name, kind and size, opening
   under this invite, a proof that verifies, a name that is the claim's hash, a code that is not its
   own or a member's); once spent, only the taken claim's note and its own answer, each at most 4,096 (a claim 16,384)
   bytes. Everything else goes in one sweep.
3. While waiting, it spends the link on the kept claim whose name sorts first, and saves that before
   anything else. From spent, it makes the pair space first and then issues today's invitation (a plain
   link appends the join request at once; a secure link signs and appends nothing), so a connection that
   drops leaves no join request behind and the next round answers the same claim. It saves the invitation, writes the answer, and saves `answered`.
   From answered, a reply signed by the claim's code keys means the answer was read: it saves that,
   then deletes the drop. In a secure link the reply's nonce must open the commitment, or the reply is
   ignored, and the drop stands until both people have answered (**The compare**, below).
4. Any device of the inviter deletes a drop whose iCloud open time is more than a day and ten minutes
   old, whether it made it or not.
5. The opener's phone, for each link it took: a drop that is gone before an answer ends its part
   (`gone`). An answer is taken only if it names this member, is signed with the link's keys, is for
   the link's room, answers this claim's code and ends no later than the link. Then it writes the
   reply over its own claim, leaves the drop, and in a plain link takes the invitation with today's
   `redeem`. It saves that it is replying before it does: if the drop is then gone, the reply was read. An
   answer from iCloud that proves the reply was not stored, or no connection at all, clears that mark. A claim somebody deleted is written again, but only while the drop holds no answer: once
   any answer is there the link is spent, and an opener who lost waits for the drop to go (`gone`)
   rather than write its claim again every round.

**Taken by Claude while building, PROPOSED.** Each is a default, not a constraint.

- Each person whose link is opened is offered a pair space of their own, and the same one for a second link of theirs.
- A rescind that lands while the link is being answered stays: the stage is read again after each wait, and an
  invitation already issued is taken back.
- A spent mark that cannot be saved is saved again before anything is answered, on the next round.
  Nothing is answered until it is on disk, so a second claim still never is.
- Closing a link before its end (rescind, a drop gone, the trip wire, a dead link) takes back an
  invitation the room shows as open whose joiner and commitment are the taken claim's, even when the
  device lost the copy it issued. A link that simply ends writes nothing: the invitation lapses at the
  same moment.
- The opener keeps the signed claim, not the link's secret, so it can write the same claim again. The
  making device keeps the secret, so it can show the link again; `openInviteLink` returns it only
  while the link is waiting.
- The opener joins the drop before saving anything, so a drop that is refused or gone saves nothing.
  A claim write that fails for any other reason is kept and written again on the next round.
- `OpenInvite.issue` gained an overload that takes the id, because the drop must exist before the
  link can name it and the drop is named after the link's id.

**For M57.** The iCloud read of a drop has to bring back whole records, every field, and their size,
the way `OpenDropNote(record:fields:storedAt:)` reads them. A fetch that names only `kind` and
`sealed` in its desired keys sees a record with an extra field as a small note, and the trip wire
never counts the rest. `OpenDropContract` rule D11 checks this through `OpenDropForger`, which the
iCloud test store has to conform to.

**The compare.** The answer to a secure link says `staysOpen`: its drop stands until both people have
answered. An opener who presses They Do Not Match writes a signed reply that `refuses`, and the inviter's
round closes the link. An inviter who presses it, or rescinds, deletes the drop, and an opener who finds
it gone knows the link is over. After two matches the inviter's device deletes the drop once the opener's
phone has collected everything written to it. If that is never heard, the drop goes at 24 hours. An older
version of the app on either phone is not told of a refusal until the link ends.

**For the owner.** The inviter's other devices can rescind a link, by deleting its drop, but cannot run
its compare or show its status: the link's state lives on the device that made it.

**What two tests check, exactly.** `theOpenerLearnsNoNameNoMemberAndNoContent` searches the link, the
answer and the opener's state file for three shared names, two room names, a message and the other
members' ids; it sets no picture, so pictures are covered only by the answer carrying none.
`aSyncPacketIsByteForByteWhatItWas` compares the field names of every packet written during a link
join with those of a code join; packets are sealed with fresh keys, so their bytes cannot be compared.

<!-- COPY END a9c33d17 -->

<!-- COPY BEGIN 92326f6c [NEEDS HUMAN REVIEW] -->

## The drop on iCloud, as built (M57)

> **Built, unproven on CloudKit.** None of the live suites below has run. They need two simulators
> signed into two Apple Accounts, which only the owner can provide.

`CloudKitMailbox+OpenDrops.swift` keeps the `OpenDropMailbox` seam on iCloud, and `OpenDropRecord.swift`
turns a note into a record and back. The names that reach iCloud, permanent once a build writes them:
the zone `Open-<invite id>` (the id as `UUID().uuidString` writes it) in the inviter's private
database; a zone-wide `CKShare` with public permission read-write, no title and no picture; the record
type `OpenDrop` with the fields `kind` (STRING) and `sealed` (BYTES), in `CloudKit/schema.ckdb`, named
`claim-<hex>` and `answer-<hex>` as M35 chose. `CloudKitMailbox.makesOpenDrops` is the one line that
turns making links off.

How each call meets iCloud, and the choices in it, are in
[the architecture](../architecture.md#an-open-links-drop) and
[the decision](../decisions.md#the-icloud-drop-reads-its-own-record-type-whole-and-leaves-every-other-type-unread).
The tests are listed in [testing](../testing.md#open-links-on-icloud).

<!-- COPY END 92326f6c -->

<!-- COPY BEGIN 4152a1a8 [NEEDS HUMAN REVIEW] -->

## Only the owner can prove

These need two simulators signed into two different Apple Accounts, which nothing on the build Mac
has until the owner signs them in. Each run erases data in both accounts: every `Pair-` and `Open-`
zone, the first account's deathmark, and made-up devices' records in its device zone. Use accounts
that hold nothing anybody wants.

1. **A non-owner joins a zone-wide share with public read-write permission and writes into it**
   (the design doc's section 9, first item; contract rules D2, D3, D5, D7).
2. **What a public participant reveals to the owner, and what the owner's share reveals to the
   participant before and after joining** (section 9, second item; D9; guarantees 8 and 9).
3. **Whether a participant can delete another's record** (section 9, third item; D10). This changes
   only what section 5 says about burning; the design does not depend on the answer. Two accounts
   measure the owner's note only; another participant's note needs a third account.
4. **The whole join over iCloud, both modes** (`LiveOpenInviteTests`), and **a second device on one
   account rescinding** (`CloudKitOpenDropTests`, one account).

The steps:

1. Sign `outpost-alpha` (`5A43F953-128D-4FE6-9135-0D26520E02B6`) and `outpost-beta`
   (`DF6EB0C7-9FCF-45C8-A120-6349FBFA288F`) into two different Apple Accounts, both **without**
   Advanced Data Protection ([the rig doc](../simulator-rig.md): with ADP every zone write fails
   `PCSNoPublicIdentity`).
2. Import the schema into development so `OpenDrop` exists: the command in `CloudKit/README.md`, for
   `iCloud.com.microgpt.outpost`, not `iCloud.com.microgpt.carpenter` ([pre-TestFlight](../pre-testflight.md),
   "The trap").
3. From the merged `bullet-sharing` checkout, on a clean tree:
   `ERASE_SPACES=yes ~/.claude/scripts/hard-timeout 5400 Scripts/smoke-two-accounts.sh`. It builds once
   into fresh derived data, runs the one-account suite on alpha (with `CloudKitOpenDropTests`), then
   the pair suites a side on each simulator, with `LiveOpenDropContractTests alice bob` and
   `LiveOpenInviteTests ann ben`, and prints the commit it ran.
4. Read the result lines: `LiveOpenDropContractTests, alice: passed`, `LiveOpenDropContractTests, bob:
   passed`, the same for `LiveOpenInviteTests`, and `one account: passed`. Read
   `/tmp/outpost-rig-exchange/live-pair/<run>/participant-seen` and `owner-seen` (every identity
   field `nil` in both) and
   `participant-delete` (iCloud's answer, to be written into the design doc's section 5 and
   [the decisions](../decisions.md)).
5. Before any build that makes links ships: deploy the development schema to Production for the
   container the shipping app uses ([pre-TestFlight](../pre-testflight.md)), and check with
   `xcrun cktool export-schema ... --environment production | grep "RECORD TYPE"` that `OpenDrop` is
   listed.
6. On a real iPhone with ADP on, make one link and open it from the other account. The rig cannot run
   this; Apple says link-shared content is not end-to-end protected under ADP, and every note is
   sealed by the app either way.

**If a proof fails.** If step 4 shows the participant cannot join or write (proof 1), or that a name,
email address or phone number reaches the owner or the opener (proof 2), set
`CloudKitMailbox.makesOpenDrops` to `false` in one commit. Making a link then throws `OpenInviteError.unavailable` before any zone exists,
and codes, invites, pair spaces and Tap Swap are untouched. Links already sent end within a day. If an
ADP account refuses to make the share (step 6), making a link already throws `unavailable` for that
account alone. If proof 3 shows participants can delete each other's notes, nothing changes in the
code: an opener already writes its claim again when it vanishes, while no answer stands.

<!-- COPY END 4152a1a8 -->

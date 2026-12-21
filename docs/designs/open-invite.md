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

Status: being built in three parts. M35 builds the values, the seals and the drop's seam with its fake;
M56 builds the session on them; M57 puts the drop on iCloud. Nothing here has run over iCloud.

<!-- COPY END 6a94af2d -->

<!-- COPY BEGIN 84592da3 [NEEDS HUMAN REVIEW] -->

## The guarantees, approved with the doc ("Build with limits")

Each is a sentence, and beside it the tests that try to break it. A test in a `CarpenterKitTests`
suite runs under `swift test`; a `Live` or `CloudKit` suite needs the rig.

| # | Guarantee | Tests that try to break it |
|---|---|---|
| 1 | **One joiner per link.** At most one person joins through a link, however many open it: only the making device answers, it saves the spent mark before it answers, and later claims get no answer. | `OpenInviteGuaranteeTests.threePeopleOpenOneLinkAndOneJoins`, `aCopiedLinkOpenedTwiceAdmitsOnePerson`, `theInvitersOtherDeviceAnswersNoClaim` (M56) |
| 2 | **Restart safe.** A crash or restart of the making device does not let a second person in: the spent mark is stored before the attestation exists, so a crash between the two leaves the link dead, not open. | `OpenInviteGuaranteeTests.aRestartAfterTheSpendIsSavedAdmitsNobodyElse`, `aRestartAfterIssuingWritesTheSameAnswer`, `aSaveThatFailsAnswersNothing` (M56) |
| 3 | **The plain link is a bearer token.** Whoever opens a Send a Link first joins in place of the intended person; nothing ties it to a person. | `OpenInviteGuaranteeTests.whoeverOpensAPlainLinkFirstJoins` (M56) |
| 4 | **A secure link needs both matches.** Nobody joins through a Send a Secure Link unless both phones showed the same phrase and both people pressed They Match. A mismatch on either side kills the link. | `OpenInviteGuaranteeTests.nobodyJoinsUntilBothPressMatch`, `theOpenerMayMatchFirst`, `bothPhonesShowTheSamePhrase`, `eitherRefusalLeavesTheLinkSpentAndNobodyIn` (M56) |
| 5 | **The compare cannot be steered.** Somebody who intercepted the link, or swapped its contents, cannot pass the compare: the phrase covers both people's keys and a nonce committed before the inviter signed. They can still burn the link by opening it first. | `OpenInviteValueTests.aReplyWhoseNonceDoesNotOpenTheCommitmentGivesNoPhrase`, `changingAnyFieldOfTheLinkBreaksItsSignature`, `aSecretThatIsNotTheClaimKeysFailsVerification` (M35); `anInterceptorsPhraseIsNotTheIntendedPersons`, `aReplyWithAnotherNonceIsIgnored` (M56) |
| 6 | **Rescind.** After a rescind no new opener can claim, and an opener already answered is stopped if the making device rescinds before their confirmation is relayed. An opener already in is in; removal is the way out. | `OpenInviteGuaranteeTests.afterARescindANewOpenerGetsNothing`, `anAnsweredOpenerIsStoppedIfTheRescindComesBeforeTheirConfirmation`, `anOpenerAlreadyInMakesRescindThrowAlreadyInTheRoom` (M56) |
| 7 | **One day.** Nothing joins through a link after its end: both phones refuse it, the attestation ends at the same moment, and the relay refuses a lapsed attestation. | `OpenInviteValueTests.aLinkPastItsEndIsRefused`, `aLinkClaimingMoreThanADayIsRefused`, `theAttestationLifetimeIsTheLinksEnd` (M35); `nothingJoinsAfterTheEnd`, `aMatchAfterTheEndIsRefused` (M56) |
| 8 | **What the opener learns before joining.** The room's id, the inviter's id, keys and iCloud user record name, the drop's address, the end time and the mode. No list name, no members, no names, no pictures, no content. | `OpenInviteWireTests.theLinkCarriesExactlyTheseKeys`, `theLinkIsUnderTwoThousandCharacters` (M35); `theOpenerLearnsNoNameNoMemberAndNoContent` (M56) |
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
| L1 | **One link, one zone, one claim.** The zone is deleted as soon as the first valid claim is answered and that answer is read, at rescind, and at 24 hours, by any device of the inviter, not only the one that made it. | `OpenInviteLimitTests.theZoneGoesOnceTheAnswerIsRead`, `theZoneGoesAtRescind`, `theZoneGoesAtTheEndOnTheMaker`, `theZoneGoesAtTheEndOnADeviceThatNeverSawTheLink`, `theZoneGoesOnceTheOpenerIsIn` (M56); `CloudKitOpenDropTests.aSecondDeviceOnTheAccountDeletesTheDropAndTheFirstFindsItGone` (M57) |
| L2 | **Nothing but sealed notes.** The zone never contains list data, names or pictures. A claim is one record of one type with two fixed fields, at most 4,096 bytes, with no assets. | `OpenInviteValueTests.theLargestOrdinaryClaimSealsUnderTheCeiling`, `anAnswerAndAReplySealUnderTheCeiling`, `OpenDropFakeContractTests.d4ANoteOverTheCeilingIsRefusedBeforeAnythingIsStored` (M35); `anOrdinaryOpenerWritesOneNote` (M56); `CloudKitOpenDropTests.aNoteOverTheCeilingIsRefusedBeforeWriting`, `aRecordOfAnotherTypeIsDeletedUnread` (M57) |
| L3 | **A sweep on every sync round.** The inviter's device deletes every record that is not a well-formed claim or its own answer. | `OpenInviteLimitTests.everyRoundDeletesWhatIsNotAClaimOrTheMakersAnswer`, `afterTheSpendOnlyTheTakenClaimStays` (M56); `OpenDropFakeContractTests.d6TheOwnerRemovesOnlyTheNotesItNames` (M35) |
| L4 | **A trip wire.** If a sweep finds more than 20 records or more than 262,144 bytes in the zone, the device deletes the zone; the link is dead and the inviter is told to make a new one. | `OpenInviteLimitTests.twentyOneNotesKillTheLink`, `twentyNotesDoNot`, `overTwoHundredFiftySixKilobytesKillsTheLink`, `exactlyTwoHundredFiftySixKilobytesDoesNot`, `aTrippedLinkWithAnAnswerRescindsIt` (M56) |
| L5 | **Three live links per person.** Making a fourth is refused until one ends. | `OpenInviteLimitTests.aFourthLinkIsRefused`, `aLinkThatEndsFreesItsPlace`, `theCountIsThePersonsAcrossDevices` (M56) |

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

# Incognito profile: who reads the display name

An account's `@username` is its address. Anybody who has it can write to it.
The display name beside it, the answer to *who is that*, belongs to the people
the account picks:

Settings → Privacy & security → Display name → **Everyone / My contacts / Nobody**

Absent means *Everyone*, as before this setting existed.

## What "hidden" looks like

The server answers `displayName: null`, which is exactly the answer for an
account that never set a name. A hidden name cannot be told from no name. The
app then shows the `@username`, as it does for anybody without a name.

## What "My contacts" means

The people in the **owner's** address book, as for last-seen and the status.
Adding somebody does not entitle you to read their name.

## Where it applies

Every place a name leaves the server (`displayNameFor` in
`server/src/services/display_name.ts`):

| Where | Who counts as a contact |
| --- | --- |
| Lookup by username and by account id | the owner's address book |
| Your contact list | whether the owner added you too (`mutual`) |
| Group member lists | the owner's address book: a shared group is not enough |
| Your block list | never: blocking does not uncover a name |
| Phone-number matches | never: found by number counts as found by a stranger |

An account always reads its own name.

## Limits

* A name already shown is not taken back from a screen or a chat history on
  someone else's phone. Hiding it works from the next time their app asks.
* Content you send yourself (a name you sign a message with) is outside this.

## What is verified

| | |
| --- | --- |
| Implemented | Server rule at five places, app setting and a row in the privacy overview, five languages |
| Tested automatically | `server/test/display_name_privacy.test.ts` (9), `app/test/display_name_visibility_test.dart` (5). Each rule broken once on purpose and its test went red: thirteen of thirteen |
| Compiled | `tsc`, `flutter analyze` without findings |
| Confirmed on a real device | **Not yet.** And the server only does this once it runs this code |

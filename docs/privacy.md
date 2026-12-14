# What Telemio keeps

Get permission before importing, capturing or sharing a conversation. Check who can see the selected window and hear its audio. A shared window can include notifications, names and unrelated captions.

## On this Mac

| Data | Location and lifetime | How to remove it |
| --- | --- | --- |
| Selected media and caption files | Read from the location you select. A WebM conversion creates a separate MP4 at your chosen destination. | Manage originals and converted copies in Finder. Deleting a review leaves these files in place. |
| Live video and audio | The optional instant replay holds up to 15 seconds in memory. Stopping capture clears the replay buffer. Session text and measurements can remain available for review. | Stop capture, then return to sources or quit to close the session. |
| Recorded analysis | Frame geometry, timestamps and related measurements may spill into a bounded, unlinked temporary file with owner-only access. The file closes with the session or process. | Close the source or quit. |
| Reviews | By default, plain JSON at ~/Library/Application Support/Telemio/reviews.json. An existing LieToMe/reviews.json under Application Support stays in use until a Telemio archive exists. | Choose **History → Delete review** and confirm. Check both app directories if you used both names. |
| Saved sequence searches | Opt-in searches store your literal query and filter choices in ~/Library/Application Support/Telemio/searches.json. Quoted terms can reveal sensitive information. | Remove the saved entry in **Sequences**. |
| Assistant settings | macOS preferences hold provider choice, model, reasoning level, local port, alias and notice state. ChatGPT sign-in credentials use Keychain. | Change settings or sign out in **Ask AI**. Check the sign-out result if remote revocation fails. |

**Reviews and saved searches start unencrypted.** In **Saved reviews → Local history privacy**, choose **Encrypt** independently for each. Check the migrated history, then use **Remove original** if you want to discard the previous plaintext. Until cleanup completes, the original file remains readable. Losing a local Keychain key can make a protected archive unreadable. A missing key or corrupt file is an error. The app does not silently replace an unreadable protected archive with old plaintext.

The review file can include the title, source digest or meeting identifier, notes, playback position, bookmarks, goals, outcome, confirmed actions, owners, dates, feedback and evidence timing. Telemio strips automatic milestone quotes. Transcript and turn digests can link repeated content. Text copied into notes or confirmed fields remains literal. Treat backups and synced folders as additional copies.

## Temporary files and recovery

Local Meetings downloads and temporary PCM audio use private, randomly named work folders under the macOS temporary directory. Review writes use a private staging directory next to the archive. Telemio verifies staged bytes before replacing the prior archive. An interrupted save can leave the previous version intact. If the archive cannot be read, preserve it and restore a known-good backup before continuing.

At desktop startup, Telemio checks the temporary directory and its current and legacy Application Support folders. It removes abandoned work only after validating the directory identity, owner, private permissions, matching lease, released lock and expected payload. Active leases, unexpected contents, links and unmarked folders are left alone. Conversion staging sits next to the selected MP4 so it can be published without overwriting another file. After a crash, that directory is checked when selected again for conversion. Telemio keeps no directory history for recovery. Older unmarked temporary copies and operating-system download caches may remain. Deletion cannot guarantee physical erasure or remove backups.

## Exports, diagnostics and assistants

- A transcript JSON export includes speaker labels, words and times. A snapshot PNG can contain faces, captions and the displayed interface. Share only with permission. Delete exports separately in Finder.
- Sequence CSV and JSON reports include timing and measurements. [Metrics](metrics.md) reports include aggregate counts, timing and quality. Treat these as sensitive even when they omit names, media, transcript contents and file paths.
- Command-line paths and queries may appear in shell history. Output redirection, test logs, crash reports and operating-system diagnostics have their own retention. Review logs before publishing. Metrics and preview sessions use a disabled review store unless a test supplies an isolated archive.
- **Software updates** are manual only. Telemio never checks for updates in the background. Clicking **Check for updates** in **Settings → This Mac** (or **Telemio → Check for Updates…**) sends a single read-only HTTPS request to the configured release feed (defaulting to GitHub Releases) with no meeting data, metrics, or device identifiers. Any downloaded update is verified against its SHA-256 digest, `dev.lietome.app` bundle identifier, and code signature before replacing the installed app.
- **Meetings** reads from the configured loopback service. Closing the recording removes its temporary copy. Server originals and server logs remain under that service's control.
- **Ask AI → On Mac** processes the selected text with the on-device model and has no server fallback. **Just my question** excludes captions, names and signals. Choosing ChatGPT with a connected account automatically requests its model catalog, without meeting content. At the start of a recording the caption selection can include future turns. Check the range and exact request in **Review & send…** before approving a local server or ChatGPT request. The local server uses loopback. ChatGPT sends the approved question, checked captions with labels and times and any included signal or goal context to OpenAI. Signing out or closing a session cannot recall data already transmitted. Review the server or provider's logging and retention settings separately.

## Coaching

Automatic follow-up questions, participant insights and comparisons run locally. The question overlay is off by default and can appear in screen shares if enabled. Closing an evidence panel does not send its contents anywhere. The Ask AI destination hint runs locally. Only a separately reviewed external request can send selected meeting material.

Helpful and unhelpful votes are pending until you save the review. The review can retain up to 200 ratings with the category, rating, source time and a digest binding the original speaker and words to the turn. A vote adds no raw quote, face image, audio or provider response. Treat digests as sensitive. Deleting the review removes its feedback from comparisons.

Automatic Apple Intelligence selection starts off. When enabled, it receives up to six completed turns, temporary speaker aliases, a goal and three authored choices on this Mac. Words and goals can contain names. The input is limited to 4,096 bytes. The app spaces requests by at least four seconds, allows at most six per minute and suppresses repeat inputs for 45 seconds. It waits up to six seconds for a selection. No automatic path invokes Jev, ChatGPT or a network model. Use **Ask AI** to select a different destination and inspect the request.

**Adapt questions using my saved ratings** uses the reviewed feedback stored on this Mac. Turning it off leaves your saved reviews intact. Clear a saved review to remove its contribution.

## Jev

Jev starts disabled. The TypeSafe key uses a dedicated, device-only Keychain item. Settings and aggregate UTC counters are kept separately in Telemio’s Application Support folder. The ledger contains no keys, prompts, captions or provider results. Removing the key disables sending and preserves the usage counters.

A manual request submits the exact previewed JSON to [TypeSafe](https://api.typesafe.ai/docs). This includes fixed classification questions, the selected caption text and optionally one adjacent turn on either side. Telemio omits separate speaker labels, timestamps, media, measurements, facial data, goals and notes. Names or personal details inside the spoken words remain. Review the text and obtain permission. Check TypeSafe’s retention terms before sharing confidential data.

A result is a temporary suggestion. Only the classification, usage and a request digest are cached in memory for reuse within a transcript revision and settings configuration. The app does not add Jev output to a saved review or send it to another model. A cancelled request may already have reached the provider.

## Automatic reaction cues

For live speaker suggestions Telemio keeps up to 512 samples from roughly the last 21 seconds in memory, containing timestamps, temporary face tracks, boxes and mouth aperture measurements. This buffer contains no video, voice samples or full landmark meshes. A discontinuity or capture stop clears it. A match is a temporary display hint for one utterance. It never adds a persistent speaker link or assigns a sales role. A label in an overlay can be visible during screen sharing.

## Reviewed reactions

A saved recording review can include your accepted or dismissed wording, manual topics, one-turn links, timestamps and sampled track geometry. These live in an encrypted local participant store protected by a separate Keychain key. The review references a specific saved version. Graph lookup data is disposable. No original audio, video or automatic transcript text goes into the participant store. A topic or label you enter may itself contain sensitive information.

The dialogue walkthrough uses generated voices, names and captions. An optional additional source segment contains the chosen real media. Keep any such output private unless everyone concerned agrees to sharing. The optional local follow-up JSON can contain owners, action text and dates. Exported files stay separate from archive protection.

## Track inspector

The track inspector keeps a bounded index of timestamps, chart values and movement references in memory. The index contains no images, voice samples or names. A recording close-up uses the same player as the main stage. Live graph data expires after at most 30 seconds and is cleared on stop. The active index closes when the source changes. An explicitly saved recording review may keep encrypted graph data for reopening. An explicitly exported focused snapshot includes the visible participants, captions and signals. Treat it like a frame from the original recording.

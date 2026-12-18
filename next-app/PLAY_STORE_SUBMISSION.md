# Google Play submission: answers for TeemChat

Copy-ready answers for Play Console, written from what the app actually does
(checked against the code and database on 2026-12-19). If a feature changes,
update the matching answer here before the next release.

Package: `com.antigravity.virtualworld` · Developer: Elevate Remote Solutions

---

## 1. Create app

| Field | Answer |
|---|---|
| App name | TeemChat |
| Default language | English (United States) |
| App or game | App |
| Free or paid | Free |
| Declarations | Tick both (Developer Program Policies, US export laws) after reading them |

> **New personal developer accounts** (created after Nov 2023) must run a
> **closed test with at least 12 testers for 14 days** before Production
> unlocks. Organization accounts skip this. Start the closed test early.

---

## 2. Store listing (Grow > Store presence > Main store listing)

**Short description** (80 max):

```
Hang out in pixel-art spaces with friends: proximity voice, chat and games.
```

**Full description** (4000 max):

```
TeemChat is a 2D virtual world where you meet up with friends instead of just messaging them. Create a space, invite people with a link, and walk around together as pixel-art avatars.

TALK LIKE YOU ARE IN THE SAME ROOM
Voice is proximity based: walk up to someone to talk, walk away to give them space. Text chat, emotes and speech bubbles keep the conversation going when you can't talk out loud.

YOUR SPACE, YOUR WAY
- Build and decorate maps, or start from ready-made campuses, lounges and town halls
- Shared whiteboard, task boards and meeting notes for study groups and teams
- Schedule events and meetings, RSVP, and get a reminder before they start
- Play music together with shared playlists

PLAY TOGETHER
- Challenge friends to Chess, Dama, Tic-Tac-Toe and Block Drop right in chat
- Zombie Survival mode: scavenge, build and survive together in a pixel-art city

FRIENDS AND MESSAGES
- Friends list, direct messages and group chats
- Direct messages are end-to-end encrypted
- Notifications for messages, friend requests, game turns and events (you choose which)

MAKE IT YOURS
- Customize your avatar
- Earn coins every day and from games, and spend them on hats and name tags

SAFETY BUILT IN
- For ages 13 and up
- Block and report, space moderation tools, and a chat filter
- You can delete your account and its data at any time in Settings

TeemChat is free to use and supported by ads.
```

| Field | Answer |
|---|---|
| App icon (512 x 512) | `next-app/android/play-store-icon-512.png` |
| Feature graphic (1024 x 500) | **Needed**: not made yet |
| Phone screenshots (2 to 8) | **Needed**: 1080 x 1920 or similar, from the app |
| Category | Social |
| Contact email | info@elevateremotesolutions.com |
| Website | https://www.teemchat.chat (must match for AdMob `app-ads.txt`) |

---

## 3. App content (Policy > App content)

### Privacy policy
`https://www.teemchat.chat/privacy`

### App access
"All or some functionality is restricted". Reviewers need to sign in:
create a **dedicated review account** (not your own) and give its email and
password here, with the note: *"Sign in, then open or create a space from the
dashboard. Microphone permission is requested when joining voice."*

### Ads
**Yes, my app contains ads** (AdMob, shown to free and guest accounts).

### Content rating (IARC questionnaire)
| Question | Answer |
|---|---|
| Category | Social networking, forums, blogs and UGC sharing |
| Violence | Yes: Zombie Survival mode has fantasy combat against zombies, pixel-art, no gore |
| Users can interact / communicate | Yes (voice, text, DMs) |
| Shares user's physical location with others | No (only a country flag the user chose) |
| Digital purchases | No in the Android app (coin packs and plans are not sold in the app) |
| Unrestricted web browsing | No |

Expected result: around Teen / PEGI 12. Accept whatever the questionnaire gives.

### Target audience and content
- Age groups: **13-15, 16-17, 18 and over** (the sign-up age gate blocks under-13s).
- Not designed for children; no Families policy opt-in.

### Data safety
Data is **encrypted in transit**: **Yes** (HTTPS and secure WebSockets only).
Users can **request deletion**: **Yes**: in the app under Settings > Delete
account; web link: `https://www.teemchat.chat/privacy` (section on deleting
your account).

"Shared" below means sent to a third party for its own purposes. Google
Gemini (AI companion, meeting notes), LiveKit (voice), Supabase (hosting) and
Stripe (web payments) act as service providers, which Play does not count as
sharing.

| Data type | Collected | Shared | Optional? | Purposes |
|---|---|---|---|---|
| Personal info > Name | Yes (display name) | No | Required | App functionality, Account management |
| Personal info > Email address | Yes | No | Optional (guests have none) | Account management, Developer communications |
| Personal info > User IDs | Yes (account id, username) | No | Required | App functionality, Account management |
| Personal info > Other info | Yes (gender, birth date for the age gate, country) | No | Optional except birth date | App functionality, Account management |
| Financial info > Purchase history | Yes (plans and coins bought on the web) | No | Optional | App functionality |
| Location > Approximate location | Yes (from IP, by AdMob) | Yes (Google, for ads) | Required | Advertising or marketing, Fraud prevention |
| Messages > Other in-app messages | Yes (space chat, DMs, group chat) | No | Optional | App functionality |
| Photos and videos > Photos | Yes (chat attachments) | No | Optional | App functionality |
| Audio > Voice or sound recordings | Yes, **processed ephemerally** (live voice, not stored) | No | Optional | App functionality |
| Audio > Music files | Yes (playlist uploads) | No | Optional | App functionality |
| Files and docs | Yes (chat attachments) | No | Optional | App functionality |
| App activity > App interactions | Yes (by AdMob) | Yes (Google, for ads) | Required | Advertising or marketing, Analytics |
| App activity > Other user-generated content | Yes (avatars, boards, whiteboard, maps) | No | Optional | App functionality |
| App info and performance > Diagnostics | Yes (by AdMob) | Yes (Google) | Required | Analytics, Fraud prevention |
| Device or other IDs | Yes (advertising ID, push token, device type) | Yes (advertising ID, Google) | Required | App functionality, Advertising or marketing, Fraud prevention |

Not collected: precise location, contacts, calendar, health, payment card
details (Stripe handles cards on the web only), web browsing history, SMS,
call logs. The app loads no Google Analytics or Tag Manager (web only).

### Advertising ID
**Yes**, the app uses the advertising ID (AdMob): Advertising or marketing,
Analytics, Fraud prevention and security.

### Other declarations
| Declaration | Answer |
|---|---|
| Government app | No |
| Financial features | None |
| Health | No |
| News app | No |
| COVID-19 | Not applicable |
| Permissions declaration | Not required: microphone, camera and notifications are ordinary runtime permissions, and there are no foreground-service types, SMS, call log, background location or all-files access |

---

## 4. Release

1. **Testing > Internal testing** > Create release > upload
   `android/app/build/outputs/bundle/release/app-release.aab`.
2. Accept **Play App Signing** (Google keeps the app signing key; your
   `teemchat-release.jks` is the upload key).
3. Release name `1.0 (1)`. Release notes:

```
<en-US>
First release of TeemChat on Android: pixel-art spaces with proximity voice, chat, games, events and friends.
</en-US>
```

4. Add testers (an email list), install from the opt-in link, and check:
   sign in with Google, join a space, voice, chat, a DM, the shop (no coin
   packs shown), an ad on a free account.
5. Then Closed testing (if required, 12+ testers for 14 days), then Production.

---

## 5. After the app is live

- **AdMob** > Apps > TeemChat > App settings > *Add app store details*:
  link the Play listing. Ads stay limited until AdMob reviews the app.
- **AdMob** > Privacy & messaging > **GDPR**: create and publish a consent
  message for the TeemChat app (Consent, Do not consent, Manage options).
  The app already shows it before ads where required.
- Every later release: bump `versionCode` and `versionName` in
  `android/app/build.gradle`, then `npm run aab:release`.

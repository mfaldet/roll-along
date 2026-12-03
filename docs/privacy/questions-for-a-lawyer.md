# Questions for a lawyer before version 1.1 ships

Version 1.1 says the game is for players aged 9 and up, with one experience for everyone and no age question. That means the game knowingly has players under 13. The points below are the ones the code cannot settle. They are questions, not legal advice.

## 1. Does anything need a parent's consent first?

The game has no parental consent step. For a signed-in player it keeps an account identifier and a profile, and shows that profile to other players (friends, clans, leaderboards). For every player, signed in or not, it keeps gameplay records against a random number made on the phone, and Google's ad software receives technical identifiers.

- Do the account, friends, clans and leaderboards need verifiable parental consent for a child under 13? If so, what method?
- Do the anonymous gameplay records and the ads, as configured, fall within what is allowed without consent?
- Would it be simpler to keep under-13 players signed out? That would need an age question, which the owner has decided against.

## 2. Feedback

Decided: from 1.1, Settings → Send Feedback has no text box. A player picks a kind and a reason from a list, and the support email address is shown for a parent or adult. Two points remain:

- Messages typed in versions 1.0 and 1.0.1 are still stored. How long may they be kept?
- Is showing a support email address inside a game played by children acceptable as it stands?

## 3. Player search and friend requests

A signed-in player can search for other players by nickname and send a friend request to anyone. Nicknames are preset words, and there is no messaging. Is contact between strangers at this level acceptable for children?

## 4. Ads

Ads are rewarded ads from Google AdMob, requested with child treatment, a "General audiences" content cap, non-personalized, with location collection off and no advertising identifier. Is that enough, and must the policy name Google as a party that collects from children?

## 5. What the notice to parents must contain

The draft policy leaves these blank: the operator's legal name, mailing address and phone number; how many days a parent's request is answered in; how long feedback is kept.

## 6. App Store settings

- The listing is already rated 9+. Nothing to change there.
- Whether to list the game in Apple's Kids Category. That category has its own rules on ads and analytics, so it is a separate decision from the age rating.

## 7. Outside the United States

If the game is sold in the EU, the UK or other places with their own rules for children's data, which of those apply?

## The random number after deleting the game (A/B tests, 1.1)

From 1.1 the game's random install number is kept in the iPhone's Keychain,
on that device only, so a phone keeps the same A/B test variant after the
game is deleted and installed again. It usually survives deleting the game;
before 1.1, deleting the game removed it.

- It is random, linked to no person or account, never shared with other apps
  or companies, and used only by this game for analytics and A/B tests.
- Records that carry it are deleted from our servers after 90 days.
- A parent cannot remove it from the phone by deleting the game. (Erasing
  the phone removes it.)

Questions:
1. Is keeping it after the game is deleted acceptable for a game played by
   children (COPPA and the App Store Kids guidelines), given it identifies no
   one and nothing is collected while the game is not installed?
2. Should the game offer a way to reset it (for example in Settings), and
   should the policy say so?
3. Is the policy wording in privacy-policy-draft-1.1.html enough?

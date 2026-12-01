# First-device test checklist

The automated tests validate the typing engine and writing request boundaries; a simulator launch verifies the companion app starts. They do not establish keyboard accuracy or signing compatibility on your iPhone.

- Install with the sideloader you already use; retain both app and extension. Enable the keyboard and switch to it in Practice, Notes and Messages.
- Type with Full Access off and airplane mode on. Try every letter, number and symbol page, shift/caps lock, delete/held delete, return and globe switching.
- Type `teh ` and `hellp ` in English lowercase. Check correction, tap the original suggestion to undo, then repeat and press delete to undo. Move the cursor elsewhere first and confirm old correction undo is no longer offered.
- Try Yoruba `ẹ`, `ọ`, `ṣ`, grave/acute tones using long presses; check insertion, cursor movement and deletion of composed characters. Try Pidgin words such as `dey`, `wetin`, `abeg` and verify no automatic English replacement.
- Swipe `hello`, `world`, `good`, `thank` and `keyboard`. Test selecting an alternative and moving the cursor before selecting one. Report incorrect words and missed gestures without including private message text.
- Drag the space bar, rotate the phone, try left/right layouts and all heights/themes. Test an iPad if available. Enable VoiceOver and confirm individual key names, next-keyboard control and suggestions remain usable.
- Pin selected text with Full Access off. With Full Access on, copy some text and confirm it appears in clipboard history.
- Clipboard setup: in the app, Tools → Clipboard → Test clipboard access, then Settings → Apps → WianTribe Keyboard → Paste from Other Apps → Allow. With it left on Ask, the keyboard should show "📋 Allow clipboard access" after you copy something.
- Saving without the keyboard (App Store build with the App Group): in Shortcuts, add "Save Clipboard to WianTribe"; assign it to Back Tap; copy text in Safari, double-tap the back of the phone, and confirm it appears in the keyboard's 📋. Share a link from Safari with Save to WianTribe and confirm it appears. In the app, use the Paste button in Tools → Clipboard.
- Clipboard: tap 📋 → Turn on clipboard history. Copy text in Safari, switch to Notes and open the keyboard: the "📋" chip should appear in the suggestion bar and the text at the top of 📋. Copy three items while the keyboard stays open (e.g. from a Messages thread) and confirm all three appear. Paste, pin, copy and delete cards; clear recent and confirm pins stay. Copy a password from Passwords or a password manager and confirm it is not recorded. Note whether iOS shows any "Allow Paste" prompt when the keyboard reads the clipboard.
- Confirm a password field uses Apple's keyboard. Confirm URL/email/number fields do not learn words or apply sentence suggestions/autocorrect.
- Open the voice editor, deny permissions, then retry with permissions allowed. Start/stop twice, leave the screen while recording and background the app; recording must stop. Check the next recording isn't stopped by callbacks from the previous one.
- Connect a test writing service. Check an invalid URL/token, network outage, missing Full Access, changed text selection and a successful rewrite. Only replace selected text after reviewing the returned result.
- With learning off, type new words and confirm they aren't retained. With learning on, try a harmless new word, then clear learned words. Clear clipboard and pinned text in each sandbox when using the default sideload build.

- Languages: hold the language key, add French, German, Russian and Arabic. Check each layout, long-press accents, suggestions, autocorrect undo and swipe. Turn multilingual typing on, type an English sentence with a Spanish word, and confirm the Spanish word isn't changed. Check Turkish capitals (i → İ) and that Arabic has no shift key.
- Feel: key pop-up preview on letters, numbers and symbols; key clicks with the phone's Keyboard Clicks setting on and off; hold comma and period for more punctuation. Try every theme including Auto in light and dark mode, accent colours and key outlines. On a Home-button iPhone confirm the 🌐 key shows; on Face ID iPhones it shouldn't.
- Emoji: browse every category, use search in English and another language, set a skin tone by holding 👋, and confirm Recents.
- Editing panel: arrows (hold to repeat), word and line jumps, copy/cut/paste and delete word in Notes.
- Handwriting: write several words in your language; check alternatives replace the word. Watch for the keyboard closing unexpectedly (a memory limit), and report the device model if it does.
- Many apps: open the keyboard in five or more apps (Messages, Notes, Mail, Safari, the Claude app), leaving each with the keyboard up, and go back to each one. The keys must show at once every time. Then the keyboard's memory report should say "keyboard copies N (1 with keys)" or close to it, not one copy with keys per app.
- Long selections: in Messages, type three lines, select all of them and run Spelling and grammar. The result must cover every line, and Replace must change all three lines and nothing else. Repeat in another app (Notes, Mail, the Claude app), with a blank line between paragraphs, with nothing selected (cursor at the end), with only the middle line selected, and with Copy and Cut in the editing panel; check that Undo last AI replacement restores the text.
- Translate & write on iOS 26: download a language in the app, then translate selected text and typed text in the keyboard, and try grammar and tone on a device with Apple Intelligence. Repeat with airplane mode on.
- App languages: switch the iPhone to Spanish, French, Portuguese, German and Arabic and check the app's text fits and reads naturally (Arabic right to left).

No real-device tests have been performed by the repository's CI. The initial 667-word dictionary and geometric swipe decoder need broader testing and tuning before a public release.

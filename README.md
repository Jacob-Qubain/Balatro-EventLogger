# Event Logger (Balatro mod)

Event Logger records the decisions you make while playing Balatro, so they can be used to research how
to coach players. It has no on-screen interface and doesn't change the game.

## Install

1. Install [Steamodded](https://github.com/Steamodded/smods/wiki), the Balatro mod loader, if you
   don't have it. Its guide also installs Lovely, which Steamodded needs.
2. Unzip this download and put the `EventLogger` folder in Balatro's `Mods` folder:
   - macOS: `~/Library/Application Support/Balatro/Mods/`
   - Windows: `%AppData%\Balatro\Mods\`
3. Start Balatro. "Event Logger" appears in the Mods menu.

## Play

Play normally. Every run is recorded from start to finish, including runs you quit and continue later.
Please play unseeded runs; seeded runs are recorded but marked as seeded.

## Send your data

Your runs are saved in one folder:

- macOS: `~/Library/Application Support/Balatro/BalatroRunData`
- Windows: `%AppData%\Balatro\BalatroRunData`

Zip the whole `BalatroRunData` folder and send the zip back. You can keep playing afterwards; new runs
are added to the same folder.

## What is recorded

Only Balatro gameplay: the cards in your hand and deck, what you play and discard, scores, jokers,
shop items and purchases, money, and the game and mod versions, plus the names of your other
installed mods. `player_id.txt` holds a random code that keeps your runs together. It isn't linked to
your name or account.

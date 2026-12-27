# Design principles

The values live in [`NotchTheme.swift`](../NotchPill/Views/NotchTheme.swift). Use its names, not new numbers. Older specs under `docs/superpowers` record past decisions; where they differ, the code wins.

## Look

- The pill grows out of the hardware notch, so its surface is true black.
- An open card's outline includes the whole notch. Nothing is drawn behind the camera.
- Each card has one left edge. Metadata lines up on the right.
- For agent status, green is working and orange is waiting for you. Elsewhere green also marks added lines and orange a failed command. Do not use either as decoration.
- Set text strength with the theme's primary, secondary and tertiary levels, not with a new grey.
- If usage cards do not fit, scale them down. Do not make them scroll.

## Motion

- Use the `NotchMotion` tokens. A new duration or spring needs a reason.
- Growing may overshoot slightly. Shrinking never does.
- Swapping content inside a card changes opacity only, so text does not slide around. Moving to another card may shift the arriving card slightly sideways; the leaving card only fades.
- Follow Reduce Motion everywhere.

## Checking

- Look at the card at the smallest and largest size setting, and with long names.
- Check with Reduce Motion on.
- Compare the card pictures the tests make, then the running app. The [verify skill](../.claude/skills/verify/SKILL.md) covers both.

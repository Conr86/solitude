let sampleText = """
# Chapter One

## The Lighthouse

The keeper had not spoken to anyone in *eleven days*, and the silence had begun to feel less like an absence and more like a **companion**. Each morning he climbed the hundred and twelve steps, wiped the salt from the lens, and wrote a single line in the log.

> Wind from the north-east. Sea moderate. No ships.

Some days he wrote more. On the ninth day he had written ***nothing at all***, and the blank line had frightened him more than any storm.

He found the letter wedged beneath the door — *damp*, the ink bled to the colour of bruises. The handwriting was his sister's: careful, slanted, a little impatient. **She was coming back.** Not *soon*, not *perhaps*, but on the next tide.

“You read it, then,” said the boatman, leaning on the rail. “She said you *would*, eventually, though she didn't say **when**, and I wasn't about to ask.” He waited for an answer that didn't come. "Straight quotes too," he added, "and one that never closes, running on past the end of the line until the paragraph stops

***

### Notes for testing

Unicode and surrogate pairs: café, naïve, Ålesund, 灯台守, 🌊 waves 🌊, and a *mixed 🌊 italic* run.

Nested emphasis: **bold with *italic* inside** and *italic with **bold** inside*.

Underscores: __bold__, _italic_, but snake_case_words stay plain.

Unclosed markers stay visible: *this never closes, nor does **this.

A long paragraph to test wrapping and arrow keys across hidden markers on wrapped lines: the **tide** came in the way it always did, *patiently*, without regard for what the keeper wanted, filling the rock pools one by one until the causeway was gone and the island was an island again, and he was alone with the **light**, the *log*, and the letter.

* * *

The end of the sample.
"""

# Pictures

The app icon, `Mark` and `MarkCompact` are drawn from the desktop app's star (`build/logo-hasht.svg` and `build/logo-hasht-compact.svg` there). The icon is the whole picture without rounded corners, which the system cuts; its dark version is the same, as on the Mac, and its tinted version is grey on black. The marks are the star alone, clear where the wave is cut; `MarkCompact` is for 28 points and less. Their light versions are the same star darkened, a placeholder like the light palette.

# Colours

Each colour is defined once here and used by name. No hex value is written in a view.

- **Dark** values are the desktop app's tokens (its foundation stylesheet). Dark is the designed theme.
- **Light** values ("Any" appearance) are **placeholders**. The light palette is not designed yet and will be shared with the desktop app. Do not treat them as final.
- **Increased contrast** variants exist for both appearances. Light variants are placeholders too. Verify on hardware. Dark tertiary text is for large type on Background or Surface1 only. Use secondary for small metadata. Use recording red for symbols on raised surfaces.

## Roles made from these colours

They are defined once, in `Design/Theme.swift`: the fill, edge and ink of a timestamp, the fill of the Record button, the wash under the words of a button that deletes, and the opacities of the live trace. They need no colour sets of their own. The widget extension keeps a copy of the trace's opacities in `ActivityTrace.swift`.

## Contrast

Ratios to 1, calculated from the values in this catalogue with the WCAG formula. Each cell reads dark / light / dark with increased contrast / light with increased contrast. The light columns are of placeholder values. Colours with an opacity are blended in sRGB first. System materials, disabled states and dimming change what is seen, and need a look on a device.

| Foreground | Background | Surface1 | Surface2 | Surface3 |
|---|---|---|---|---|
|TextPrimary|15.37 / 16.29 / 21.00 / 21.00|14.31 / 17.63 / 19.58 / 21.00|12.79 / 15.30 / 17.65 / 19.54|11.87 / 14.19 / 16.20 / 18.36|
|TextSecondary|10.03 / 8.18 / 16.02 / 14.64|9.33 / 8.85 / 14.93 / 14.64|8.34 / 7.68 / 13.46 / 13.62|7.74 / 7.13 / 12.36 / 12.80|
|TextTertiary|5.38 / 6.01 / 10.37 / 8.89|5.00 / 6.51 / 9.67 / 8.89|4.47 / 5.65 / 8.71 / 8.27|4.15 / 5.24 / 8.00 / 7.77|
|Accent|8.48 / 5.61 / 12.45 / 10.20|7.89 / 6.07 / 11.61 / 10.20|7.05 / 5.27 / 10.47 / 9.50|6.54 / 4.89 / 9.61 / 8.92|
|AccentStrong|11.13 / 7.89 / 15.86 / 14.17|10.36 / 8.53 / 14.79 / 14.17|9.26 / 7.41 / 13.33 / 13.19|8.59 / 6.87 / 12.23 / 12.39|
|AccentDeep|3.93 / 3.37 / 6.74 / 7.08|3.66 / 3.65 / 6.28 / 7.08|3.27 / 3.16 / 5.66 / 6.59|3.03 / 2.93 / 5.20 / 6.19|
|Companion|8.68 / 5.77 / 12.96 / 10.32|8.08 / 6.24 / 12.08 / 10.32|7.22 / 5.42 / 10.89 / 9.61|6.70 / 5.02 / 9.99 / 9.03|
|Recording|5.77 / 6.07 / 8.71 / 8.95|5.37 / 6.57 / 8.12 / 8.95|4.80 / 5.70 / 7.32 / 8.33|4.45 / 5.29 / 6.72 / 7.82|
|Success|7.06 / 5.94 / 10.93 / 9.44|6.57 / 6.43 / 10.19 / 9.44|5.87 / 5.58 / 9.18 / 8.78|5.45 / 5.17 / 8.43 / 8.25|
|Warning|8.49 / 6.31 / 12.20 / 8.47|7.90 / 6.83 / 11.37 / 8.47|7.06 / 5.93 / 10.25 / 7.88|6.55 / 5.50 / 9.41 / 7.40|
|Speaker1|10.17 / 5.82 / 12.60 / 10.20|9.46 / 6.30 / 11.75 / 10.20|8.46 / 5.47 / 10.59 / 9.49|7.85 / 5.07 / 9.72 / 8.92|
|Speaker2|8.65 / 5.81 / 12.52 / 10.30|8.05 / 6.29 / 11.67 / 10.30|7.20 / 5.46 / 10.52 / 9.58|6.68 / 5.06 / 9.66 / 9.00|
|Speaker3|9.12 / 5.82 / 12.60 / 10.30|8.49 / 6.30 / 11.75 / 10.30|7.59 / 5.47 / 10.59 / 9.59|7.04 / 5.07 / 9.72 / 9.01|
|Speaker4|8.63 / 5.87 / 12.60 / 10.34|8.03 / 6.35 / 11.74 / 10.34|7.18 / 5.51 / 10.59 / 9.62|6.66 / 5.11 / 9.72 / 9.04|
|Speaker5|7.72 / 5.81 / 12.51 / 10.35|7.18 / 6.29 / 11.66 / 10.35|6.42 / 5.46 / 10.51 / 9.63|5.96 / 5.06 / 9.65 / 9.05|
|Speaker6|11.34 / 5.81 / 13.96 / 10.38|10.56 / 6.29 / 13.01 / 10.38|9.44 / 5.46 / 11.73 / 9.66|8.76 / 5.06 / 10.77 / 9.07|

The six speakers are the desktop's `--speaker-1` to `--speaker-6`, given in the order in which they first speak.

What the desktop look uses beyond these pairs:

| Pair | Ratios | Note |
|---|---|---|
| Label of the Record button on its fill | 8.48 / 7.89 / 12.45 / 10.20 | The fill is Accent, and AccentStrong in light, where Accent gives only 5.61. |
| Label of the Stop button on Recording | 5.77 / 6.07 / 8.71 / 8.95 | |
| Red words of a button that deletes, on their wash | 4.99 over Background and 4.59 over the sheet in dark, 5.28 over Background in light | Measured in screenshots: the system blends the wash, which is Recording at half strength. At full strength the words had 4.08 and 3.76. |
| Label of a grey button over Background | 8.97 / 12.21 | Measured in screenshots. |
| Timestamp and its check on their fill, over Background | 8.79 / 13.49 / 17.06 / 16.54 | The ink is AccentStrong in dark and TextPrimary otherwise. Not measured on other surfaces. |
| Time and symbol of the line that plays, on Accent | 8.48 / 5.61 / 12.45 / 10.20 | |
| Line beside a selected row, Accent on Surface3 | 6.54 / 4.89 / 9.61 / 8.92 | The row is also raised. |
| Timestamp fill, edge, against Background | 1.27 / 1.21 / 1.23 / 1.27, 1.38 / 1.28 / 1.35 / 1.36 | Decoration. |
| Warning in the page: title, words, on its fill over Background | 10.70 / 12.14 / 14.87 / 15.11, 6.98 / 6.10 / 11.34 / 10.54 | The fill is Warning at 20%. Warning on it is for the symbol: 5.91 / 4.71 / 8.63 / 6.10. |
| Trace: middle line, frame, against Background | 1.32 / 1.24 / 6.74 / 7.08, 1.37 / 1.18 / 2.41 / 2.84 | Decoration. With increased contrast the line is AccentDeep. |
| Trace: bars from old to new, against Background | 2.23 / 1.73, 4.70 / 3.02, 5.56 / 3.53, 7.05 / 4.52 | Dark / light. 12.45 / 10.20 with increased contrast, without opacity. The state is always said in words too. |
| Trace: head; still level and its rail, against Background | 8.18 / 5.37 / 12.45 / 10.20; 6.40 / 4.07 / 12.45 / 10.20, 1.22 / 1.17 / 1.18 / 1.23 | |

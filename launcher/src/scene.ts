// The moonlit Leonida bay scene behind Play and the top header, painted purely
// from the active theme's --sky-* / --sun / --lit / --sea / --night tokens.
const fronds =
  'M0 0C-32 -28 -78 -26 -108 6C-72 -8 -36 -4 0 0' +
  'M0 0C-24 -46 -66 -66 -102 -52C-62 -44 -28 -24 0 0' +
  'M0 0C-6 -50 18 -84 56 -94C32 -62 16 -32 0 0' +
  'M0 0C28 -36 72 -42 104 -20C66 -18 30 -10 0 0' +
  'M0 0C36 -8 74 10 88 44C60 16 30 6 0 0' +
  'M0 0C-28 6 -60 28 -66 60C-46 28 -22 10 0 0' +
  'M0 0C14 -48 48 -72 86 -64C50 -52 24 -28 0 0'

function palm(x: number, y: number, size: number, flip = 1): string {
  return `<g transform="translate(${x} ${y}) scale(${size * flip} ${size})"><path d="M-7 0C-2 72 -15 154 -38 248H-9C7 154 11 72 6 0Z"/><path d="${fronds}"/></g>`
}

const shore = 350

// Background hazy skyline for atmospheric depth.
const farTowers: [number, number, number][] = [
  [215, 36, 48], [260, 44, 72], [312, 34, 62], [362, 48, 92],
  [478, 42, 118], [588, 46, 108], [692, 40, 82], [744, 52, 66], [808, 38, 46],
]

// Hero Art-Deco Leonida / Vice Bay waterfront skyline: [x, width, height, spireHeight].
const towers: [number, number, number, number][] = [
  [288, 52, 64, 0],
  [344, 42, 98, 16],
  [390, 56, 78, 0],
  [450, 44, 134, 28],
  [498, 60, 104, 12],
  [562, 46, 152, 34],
  [612, 64, 112, 0],
  [680, 48, 86, 18],
  [732, 58, 58, 0],
]

// Upper sky starfield: [x, y, radius, opacity] + 4-point hero stars (clear of the 72px header seam).
const pinStars: [number, number, number, number][] = [
  [92, 98, 1.3, 0.85], [164, 126, 1.0, 0.65], [244, 92, 1.4, 0.8],
  [318, 114, 1.1, 0.55], [386, 86, 1.2, 0.7], [462, 102, 1.0, 0.5],
  [724, 90, 1.3, 0.8], [798, 118, 1.1, 0.65], [866, 88, 1.5, 0.9],
  [942, 112, 1.0, 0.6], [1038, 96, 1.3, 0.75], [1096, 134, 1.1, 0.5],
  [124, 168, 0.9, 0.45], [278, 152, 1.0, 0.45], [826, 158, 1.0, 0.5],
  [992, 162, 0.9, 0.4], [664, 106, 1.1, 0.6], [428, 138, 0.9, 0.4],
]

const diamondStars: [number, number, number][] = [
  [212, 104, 6.5],
  [758, 106, 7.5],
  [914, 134, 5.5],
]

function diamond(cx: number, cy: number, r: number): string {
  const k = r * 0.24
  return `<path d="M${cx} ${cy - r}L${cx + k} ${cy - k}L${cx + r} ${cy}L${cx + k} ${cy + k}L${cx} ${cy + r}L${cx - k} ${cy + k}L${cx - r} ${cy}L${cx - k} ${cy - k}Z"/>`
}

function bay(): string {
  const towerShapes = towers.map(([x, w, h, spire]) => {
    const top = shore - h
    const body = `<rect x="${x}" y="${top}" width="${w}" height="${h}"/>`
    const crown = h >= 100
      ? `<rect x="${x + 6}" y="${top - 9}" width="${w - 12}" height="9"/>`
      : ''
    const mast = spire > 0
      ? `<rect x="${x + w / 2 - 1}" y="${top - (h >= 100 ? 9 : 0) - spire}" width="2" height="${spire}"/>`
      : ''
    return body + crown + mast
  }).join('')

  const beacons = towers
    .filter(([, , , spire]) => spire >= 18)
    .map(([x, w, h, spire]) => `<circle cx="${x + w / 2}" cy="${shore - h - (h >= 100 ? 9 : 0) - spire}" r="2.2"/>`)
    .join('')

  // Crisp Art-Deco skyscraper window grids + horizontal neon penthouse trims.
  const windows = towers.flatMap(([x, w, h]) => {
    const cols = Math.max(2, Math.floor((w - 14) / 11))
    const rows = Math.max(2, Math.floor((h - 24) / 14))
    const items: string[] = []
    for (let r = 0; r < rows; r++) {
      for (let c = 0; c < cols; c++) {
        if ((x + r * 7 + c * 13) % 5 === 0) continue
        if ((x + r * 3 + c * 5) % 3 === 1) continue
        items.push(`<rect x="${x + 8 + c * 11}" y="${shore - h + 13 + r * 14}" width="4.5" height="6.5" rx="0.8"/>`)
      }
    }
    return items
  }).join('')

  const neonTrims = towers
    .filter(([, , h]) => h >= 86)
    .map(([x, w, h]) => `<rect x="${x + 4}" y="${shore - h + 4}" width="${w - 8}" height="2.2" rx="1.1"/>`)
    .join('')

  // Sweeping cable-stayed causeway bridge on the right bay horizon.
  const bridgePylons = [
    '<path d="M844 350L852 276L860 350Z"/>',
    '<path d="M956 350L964 282L972 350Z"/>',
    '<rect x="786" y="330" width="268" height="4.5" rx="1"/>',
    '<path fill="none" stroke="currentColor" stroke-width="1.2" opacity="0.65" d="M852 282L808 331M852 288L824 331M852 282L898 331M852 288L882 331M964 288L920 331M964 294L938 331M964 288L1012 331M964 294L994 331"/>',
  ].join('')

  const bridgeLights = [806, 828, 852, 876, 900, 924, 948, 964, 988, 1012]
    .map(x => `<circle cx="${x}" cy="328.5" r="1.6"/>`)
    .join('')

  // Perspective-tapered shimmering moonlight column over the bay directly beneath the moon.
  const glints: [number, number, number, number][] = [
    [580, 358, 286, 0.85],
    [586, 369, 232, 0.78],
    [574, 381, 206, 0.72],
    [584, 394, 168, 0.68],
    [577, 408, 134, 0.62],
    [583, 423, 98, 0.55],
    [578, 439, 68, 0.46],
    [582, 454, 44, 0.36],
  ]

  const glintBars = glints
    .map(([cx, y, w, op]) => `<rect x="${cx - w / 2}" y="${y}" width="${w}" height="4.5" rx="2.25" opacity="${op}"/>`)
    .join('')

  // Subtle scattered water ripples reflecting city neon.
  const cityGlints = [
    [354, 366, 42], [462, 376, 56], [646, 372, 48], [712, 386, 36], [856, 364, 32], [964, 368, 28],
  ].map(([x, y, w]) => `<rect x="${x}" y="${y}" width="${w}" height="2.6" rx="1.3"/>`).join('')

  return `<svg class="scene-bay" viewBox="0 0 1160 470" preserveAspectRatio="xMidYMax slice">
    <defs>
      <radialGradient id="moon-halo" cx="50%" cy="50%" r="50%">
        <stop class="halo-core" offset="0"/>
        <stop class="halo-mid" offset="0.42"/>
        <stop class="halo-edge" offset="1"/>
      </radialGradient>
      <linearGradient id="moon-face" x1="0.15" y1="0.1" x2="0.85" y2="0.9">
        <stop class="moon-hi" offset="0"/>
        <stop class="moon-lo" offset="1"/>
      </linearGradient>
      <linearGradient id="sea" x1="0" y1="0" x2="0" y2="1">
        <stop class="sea-far" offset="0"/>
        <stop class="sea-mid" offset="0.45"/>
        <stop class="sea-near" offset="1"/>
      </linearGradient>
      <linearGradient id="horizon-band" x1="0" y1="0" x2="1" y2="0">
        <stop class="horizon-edge" offset="0"/>
        <stop class="horizon-peak" offset="0.5"/>
        <stop class="horizon-edge" offset="1"/>
      </linearGradient>
      <mask id="moon-cut">
        <rect width="1160" height="470" fill="#000"/>
        <circle cx="580" cy="186" r="96" fill="#fff"/>
        <circle cx="622" cy="158" r="82" fill="#000"/>
      </mask>
    </defs>

    <!-- Starfield in upper twilight zenith -->
    <g class="stars">
      ${pinStars.map(([x, y, r, op]) => `<circle cx="${x}" cy="${y}" r="${r}" opacity="${op}"/>`).join('')}
      ${diamondStars.map(([x, y, r]) => diamond(x, y, r)).join('')}
    </g>

    <!-- Atmospheric lunar halo + waxing crescent moon -->
    <circle class="moon-halo" cx="580" cy="196" r="245" fill="url(#moon-halo)"/>
    <circle class="sun moon-disc" cx="580" cy="186" r="96" fill="url(#moon-face)" mask="url(#moon-cut)"/>

    <!-- Drifting twilight cloud strata -->
    <path class="cloud" d="M-80 124C90 102 220 132 372 116C318 138 175 148 -80 144ZM748 92C890 70 1015 100 1240 84V112C1040 120 892 114 748 92ZM165 212C285 198 378 218 476 208C406 226 276 228 165 212ZM686 224C792 212 886 230 988 220C914 238 784 240 686 224Z"/>

    <!-- Far atmospheric skyline silhouette -->
    <g class="town-far">
      ${farTowers.map(([x, w, h]) => `<rect x="${x}" y="${shore - h}" width="${w}" height="${h}"/>`).join('')}
    </g>

    <!-- Cable-stayed causeway bridge -->
    <g class="bridge">${bridgePylons}</g>

    <!-- Foreground Art-Deco Leonida / Vice City skyline & coastal ridges -->
    <g class="town">
      ${towerShapes}
      <path d="M-900 ${shore}V324C-600 304 -260 330 40 316C148 300 220 322 292 330V${shore}ZM788 ${shore}V328C890 310 1010 322 1160 306C1420 324 1700 302 2060 326V${shore}Z"/>
    </g>

    <!-- Skyscraper windows, rooftop neon accents, bridge lights & aviation beacons -->
    <g class="lit">${windows}${bridgeLights}</g>
    <g class="neon-trim">${neonTrims}</g>
    <g class="beacon">${beacons}</g>

    <!-- Moonlit bay water + horizon sheen + liquid moonlight reflections -->
    <rect fill="url(#sea)" x="-900" y="${shore}" width="2960" height="122"/>
    <rect class="horizon-glow" x="120" y="${shore - 1}" width="920" height="4" fill="url(#horizon-band)"/>
    <g class="glint">${glintBars}</g>
    <g class="glint-soft">${cityGlints}</g>

    <!-- Framing coastal palm silhouettes -->
    <g class="near">${palm(108, 166, 1.24)}${palm(1058, 134, 1.36, -1)}</g>
    <g class="nearer">${palm(38, 254, 0.88)}${palm(1124, 236, 0.96, -1)}</g>
  </svg>`
}

export function scene(): string {
  return `<div class="scene" aria-hidden="true">${bay()}</div>`
}

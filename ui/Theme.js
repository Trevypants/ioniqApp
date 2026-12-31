.pragma library
/*
 * Theme.js - Single source of truth for all IONIQ/Kia/Genesis Control, Terminal,
 * TouchKeyboard, and SplitPanel colors (strict ES5 for Qt 5.4 / Gen5W_L).
 *
 * Edit any hex color below to retheme all QML surfaces at once:
 *   - KIA           : always-dark neon purple / violet (Kia new2.0 chrome)
 *   - KIA_BLUE      : always-dark Kia Eco cobalt blue (Kia eco3.0 EV6 chrome)
 *   - GENESIS       : always-dark obsidian + Genesis copper accent (-gui:2)
 *   - HYUNDAI_DAY   : crisp USM light mode (#GUI_DAY)
 *   - HYUNDAI_NIGHT : seamless status-bar obsidian USM dark mode (#GUI_NIGHT)
 */

var KIA_BLUE = {
    bg:             "#080B10",
    titleBg:        "#0B0F17",
    railBg:         "#080B10",
    railActiveBg:   "#111D30",
    rowPressed:     "#162640",
    cardBg:         "#0D131D",
    divider:        "#182233",
    dividerStrong:  "#223047",
    btnBg:          "#111A29",
    btnBorder:      "#2A3D5C",
    btnPressed:     "#192E4F",
    text:           "#E8EFFA",
    textStrong:     "#FFFFFF",
    textSub:        "#8499B8",
    accent:         "#4A8FE7",
    accentPressed:  "#2E6FD8",
    teal:           "#52B8D8",
    warn:           "#F59E0B",
    warnBg:         "#26F59E0B",
    danger:         "#EF5350",
    switchOff:      "#1D293B",
    toastBg:        "#14233B",
    toastErrBg:     "#7F1D1D",
    toastOk:        "#8EC2FF",
    titleShadow:    "#48000000",
    scrimKb:        "#B804080F",
    scrimModal:     "#B804080F",
    scrimBusy:      "#A804080F",

    // Terminal surface
    termBg:         "#06090F",
    termFg:         "#E8F0FC",
    termConnecting: "#8499B8",
    keyBg:          "#141F33",
    keyFuncBg:      "#0E1726",
    keyBorder:      "#253856",

    // Touch keyboard overlay
    kbBg:           "#0B111C",
    kbBorder:       "#223047",
    kbKeyPressed:   "#1A345E",
    kbKeyPressBdr:  "#6AA9F5",
    kbInputBg:      "#070B12",

    // Split-screen EV dashboard
    splitInk:       "#E8EFFA",
    splitSoft:      "#8FA4C4",
    splitMark:      "#4A8FE7",
    splitInto:      "#52B8D8",
    splitPlate:     "#121E33",
    splitLine:      "#2B4063"
};

var KIA = {
    bg:             "#09080D",
    titleBg:        "#0D0B13",
    railBg:         "#09080D",
    railActiveBg:   "#1E132F",
    rowPressed:     "#28183D",
    cardBg:         "#110E19",
    divider:        "#1F192C",
    dividerStrong:  "#2B223D",
    btnBg:          "#161221",
    btnBorder:      "#3A2D52",
    btnPressed:     "#2D1B47",
    text:           "#EDE8F5",
    textStrong:     "#FFFFFF",
    textSub:        "#958AA8",
    accent:         "#C04CFD",
    accentPressed:  "#8E28CC",
    teal:           "#F07EFF",
    warn:           "#FF8A3D",
    warnBg:         "#26FF8A3D",
    danger:         "#EF5350",
    switchOff:      "#241D33",
    toastBg:        "#211733",
    toastErrBg:     "#7F1D1D",
    toastOk:        "#F0A8FF",
    titleShadow:    "#48000000",
    scrimKb:        "#B805030A",
    scrimModal:     "#B805030A",
    scrimBusy:      "#A805030A",

    // Terminal surface
    termBg:         "#07060B",
    termFg:         "#F0EAF8",
    termConnecting: "#958AA8",
    keyBg:          "#1B1529",
    keyFuncBg:      "#14101E",
    keyBorder:      "#34284A",

    // Touch keyboard overlay
    kbBg:           "#0E0B16",
    kbBorder:       "#2B223D",
    kbKeyPressed:   "#331D4F",
    kbKeyPressBdr:  "#DF7CFF",
    kbInputBg:      "#08060D",

    // Split-screen EV dashboard
    splitInk:       "#EDE8F5",
    splitSoft:      "#9E92B8",
    splitMark:      "#C04CFD",
    splitInto:      "#F07EFF",
    splitPlate:     "#1C142B",
    splitLine:      "#3A2D52"
};

var GENESIS = {
    bg:             "#0A0A0C",
    titleBg:        "#0E0E11",
    railBg:         "#0A0A0C",
    railActiveBg:   "#1B1612",
    rowPressed:     "#221C16",
    cardBg:         "#111114",
    divider:        "#1E1E24",
    dividerStrong:  "#282830",
    btnBg:          "#16161A",
    btnBorder:      "#322E2A",
    btnPressed:     "#29211A",
    text:           "#ECEAE6",
    textStrong:     "#FFFFFF",
    textSub:        "#8A857E",
    accent:         "#CFA06E",
    accentPressed:  "#B28352",
    teal:           "#D8B384",
    warn:           "#F59E0B",
    warnBg:         "#26F59E0B",
    danger:         "#EF5350",
    switchOff:      "#222228",
    toastBg:        "#1C1A18",
    toastErrBg:     "#7F1D1D",
    toastOk:        "#E5C198",
    titleShadow:    "#48000000",
    scrimKb:        "#B8000000",
    scrimModal:     "#B8000000",
    scrimBusy:      "#A0000000",

    // Terminal surface
    termBg:         "#0A0B0D",
    termFg:         "#ECEAE6",
    termConnecting: "#8A857E",
    keyBg:          "#1A191D",
    keyFuncBg:      "#141418",
    keyBorder:      "#2E2B28",

    // Touch keyboard overlay
    kbBg:           "#0E0E11",
    kbBorder:       "#282830",
    kbKeyPressed:   "#2B2219",
    kbKeyPressBdr:  "#CFA06E",
    kbInputBg:      "#08080A",

    // Split-screen EV dashboard
    splitInk:       "#ECEAE6",
    splitSoft:      "#B5AFA8",
    splitMark:      "#CFA06E",
    splitInto:      "#D8B384",
    splitPlate:     "#14FFFFFF",
    splitLine:      "#30FFFFFF"
};

var HYUNDAI_DAY = {
    bg:             "#F2F3F5",
    titleBg:        "#ECEEF1",
    railBg:         "#F2F3F5",
    railActiveBg:   "#E5F1F7",
    rowPressed:     "#E3EDF5",
    cardBg:         "#FFFFFF",
    divider:        "#D5D9DF",
    dividerStrong:  "#CBD0D8",
    btnBg:          "#FFFFFF",
    btnBorder:      "#C5CCD4",
    btnPressed:     "#D9EEF7",
    text:           "#222830",
    textStrong:     "#14181D",
    textSub:        "#67717D",
    accent:         "#009AD6",
    accentPressed:  "#007EB0",
    teal:           "#00A88F",
    warn:           "#D97706",
    warnBg:         "#1AD97706",
    danger:         "#C93B3B",
    switchOff:      "#D4DAE2",
    toastBg:        "#2B333B",
    toastErrBg:     "#9B2C2C",
    toastOk:        "#7DD3FC",
    titleShadow:    "#18000000",
    scrimKb:        "#99202830",
    scrimModal:     "#88202830",
    scrimBusy:      "#77202830",

    // Terminal surface (stays dark for readability)
    termBg:         "#0C1118",
    termFg:         "#E2E8F0",
    termConnecting: "#64748b",
    keyBg:          "#F8FAFB",
    keyFuncBg:      "#DFE5EA",
    keyBorder:      "#C6CFD6",

    // Touch keyboard overlay
    kbBg:           "#EAEEF1",
    kbBorder:       "#C2CCD3",
    kbKeyPressed:   "#CFEFF9",
    kbKeyPressBdr:  "#009AD6",
    kbInputBg:      "#FFFFFF",

    // Split-screen EV dashboard
    splitInk:       "#26363c",
    splitSoft:      "#62797f",
    splitMark:      "#7f9198",
    splitInto:      "#0b7f92",
    splitPlate:     "#12000000",
    splitLine:      "#30000000"
};

var HYUNDAI_NIGHT = {
    bg:             "#0A0B0D",
    titleBg:        "#0D0E12",
    railBg:         "#0A0B0D",
    railActiveBg:   "#0D1720",
    rowPressed:     "#131B24",
    cardBg:         "#0E1116",
    divider:        "#1C1F25",
    dividerStrong:  "#22262E",
    btnBg:          "#14161B",
    btnBorder:      "#2A2E36",
    btnPressed:     "#172633",
    text:           "#E6E9EE",
    textStrong:     "#FFFFFF",
    textSub:        "#7B828E",
    accent:         "#00B4F0",
    accentPressed:  "#008EC0",
    teal:           "#12D1B4",
    warn:           "#F59E0B",
    warnBg:         "#26F59E0B",
    danger:         "#EF5350",
    switchOff:      "#1D2027",
    toastBg:        "#181E27",
    toastErrBg:     "#7F1D1D",
    toastOk:        "#7DD3FC",
    titleShadow:    "#40000000",
    scrimKb:        "#B8000000",
    scrimModal:     "#B8000000",
    scrimBusy:      "#A0000000",

    // Terminal surface
    termBg:         "#0A0B0D",
    termFg:         "#E6E9EE",
    termConnecting: "#7B828E",
    keyBg:          "#161920",
    keyFuncBg:      "#12141A",
    keyBorder:      "#272B33",

    // Touch keyboard overlay
    kbBg:           "#0E1015",
    kbBorder:       "#22262E",
    kbKeyPressed:   "#143547",
    kbKeyPressBdr:  "#00B4F0",
    kbInputBg:      "#08090C",

    // Split-screen EV dashboard
    splitInk:       "#e6edf2",
    splitSoft:      "#b6c1c8",
    splitMark:      "#8fa1ad",
    splitInto:      "#4fd3e0",
    splitPlate:     "#14ffffff",
    splitLine:      "#30ffffff"
};

function palette(brand, isDay) {
    if (brand === "genesis") return GENESIS;
    if (brand === "kia_blue") return KIA_BLUE;
    if (brand === "kia" || brand === true) return KIA;
    return isDay ? HYUNDAI_DAY : HYUNDAI_NIGHT;
}

/*
================================================================================
  Nom        : gen_fi.js
  Projet     : JPEG2DVB, récepteur GMSK (chantier R3a)
  Objet      : FI de test pour le banc de j2d_rx.vhd et décodage de référence
               (récepteur flottant de la page 16, classique et itératif 3 passes)
  Auteur     : Eric PERRET
  Date       : 2026-11-28
  Version    : 1.1
  Plateforme : Node.js, aucune librairie
  Licence    : CC BY-NC 4.0
  Usage      : node gen_fi.js <Eb/N0 dB> <paquets> [Δf kHz] [ppm] [inv 0/1] [graine]
               → fi.bin (échantillons 12 bits, int16 LE), fi.txt (un échantillon par
                 ligne, lu par tb_j2d_rx_front.vhd), ref.txt (bilan)
  Historique : 1.0  2026-11-28  création
               1.1  2026-12-01  écrit aussi fi.txt pour le banc
================================================================================
*/
const fs = require('fs');
const R1 = require('./r1.js');
const a = process.argv.slice(2);
const ebn0 = +(a[0] || 6), npk = +(a[1] || 200), df = +(a[2] || 30) * 1e3, ppm = +(a[3] || 50), inv = +(a[4] || 0) === 1, graine = +(a[5] || 1);

/* paquetEssai — paquet TS de test numéroté (identique à la page 16) */
function paquetEssai(i) {
    const p = new Uint8Array(188);
    p[0] = 0x47; p[1] = 0x01; p[2] = 0x00; p[3] = 0x10 | (i & 15);
    p[4] = (i >>> 24) & 255; p[5] = (i >>> 16) & 255; p[6] = (i >>> 8) & 255; p[7] = i & 255;
    let s = Math.imul(i + 1, 2654435761) >>> 0 || 1;
    for (let j = 8; j < 188; j++) { s ^= s << 13; s >>>= 0; s ^= s >>> 17; s ^= s << 5; s >>>= 0; p[j] = s & 255; }
    return p;
}
const P = { paquet: paquetEssai, ebn0: ebn0, df: df, ppm: ppm, bfi: 2e6, ordre: 4, inv: inv, graine: graine };
const N = Math.round(npk * 204 * 16 * R1.FS / R1.RS);
const T = new R1.Emetteur(P), x = T.echantillons(N);
fs.writeFileSync('fi.bin', Buffer.from(x.buffer));
fs.writeFileSync('fi.txt', Array.from(x).join('\n') + '\n');

// référence flottante
function compter(ts, n) {
    let bons = 0, idx = [];
    for (let k = 0; k + 188 <= ts.length; k += 188) {
        const i = (ts[k + 4] << 24 | ts[k + 5] << 16 | ts[k + 6] << 8 | ts[k + 7]) >>> 0;
        if (i < n * 2) { const r = paquetEssai(i); let ok = ts[k + 1] === r[1]; for (let j = 2; j < 188 && ok; j++) { ok = ts[k + j] === r[j]; } if (ok) { bons++; idx.push(i); } }
    }
    return { bons: bons, de: idx.length ? idx[0] : -1, a: idx.length ? idx[idx.length - 1] : -1 };
}
const flux = [];
const D = new R1.Decodeur(function (ts) { flux.push(ts); });
const R = new R1.Recepteur({}, function (d) { D.entrer(d); });
for (let o = 0; o < x.length; o += 65536) { R.entrer(x.subarray(o, Math.min(x.length, o + 65536))); }
const tc = new Uint8Array(flux.length * 188); flux.forEach(function (p, i) { tc.set(p, i * 188); });
const c = compter(tc, npk);
let txt = 'Eb/N0 ' + ebn0 + ' dB, ' + npk + ' paquets, df ' + df / 1e3 + ' kHz, ' + ppm + ' ppm, inv ' + (inv ? 1 : 0) + ', graine ' + graine + '\n';
txt += 'échantillons ' + N + ', df estimé ' + R.M.dfEstime.toFixed(0) + ' Hz, MER ' + R.mer().toFixed(2) + ' dB\n';
txt += 'classique : ' + flux.length + ' paquets sortis, ' + c.bons + ' exacts (' + c.de + ' à ' + c.a + ')\n';
if (D.premiere) {
    const s2 = R.M.nMer ? R.M.eMer / R.M.nMer : 0.5, B = new R1.Bloc(D, s2, 3);
    for (;;) { const r = B.avancer(); if (r.fini) { break; } }
    const ti = B.paquets(), ci = compter(ti, npk);
    txt += 'itératif 3 passes : ' + B.nMots + ' mots, résolus par passe ' + B.bilan.map(function (b) { return b.resolus; }).join(' / ') + ', ' + ci.bons + ' exacts (' + ci.de + ' à ' + ci.a + ')\n';
}
fs.writeFileSync('ref.txt', txt);
process.stdout.write(txt);

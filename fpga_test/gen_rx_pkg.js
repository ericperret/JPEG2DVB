/*
================================================================================
  Nom        : gen_rx_pkg.js
  Projet     : JPEG2DVB, récepteur GMSK (chantier R3a)
  Objet      : génère rx_coef_pkg (demi-bande, filtre adapté C0, quart de sinus)
               d'après les formules de la page 16
  Auteur     : Eric PERRET
  Date       : 2026-11-28
  Version    : 1.0
  Plateforme : Node.js, aucune librairie
  Licence    : CC BY-NC 4.0
  Historique : 1.0  2026-11-28  création
================================================================================
*/
const FS=42.8e6, RS=54e6/11, FS2=FS/2, BT=0.5, L=4;
const sg=Math.sqrt(Math.log(2))/(2*Math.PI*BT), M=4096, dt=1/M, n=L*M, c=new Float64Array(n+1);
for(let i=0;i<n;i++){const t=-2+(i+0.5)*dt;let s=0;const K=64;for(let k=0;k<K;k++){const x=t-0.5+(k+0.5)/K;s+=Math.exp(-x*x/(2*sg*sg));}c[i+1]=c[i]+s*dt;}
for(let i=0;i<=n;i++)c[i]/=c[n];
function Q(tau){if(tau<=0)return 0;if(tau>=L)return 1;const x=tau*M,i=Math.floor(x),f=x-i;return c[i]+(c[i+1]-c[i])*f;}
function S(t){if(t<0||t>=2*L)return 0;if(t<L)return Math.sin(Math.PI/2*Q(t));return Math.cos(Math.PI/2*Q(t-L));}
function C0(t){let p=1;for(let i=0;i<L;i++)p*=S(t+i);return p;}
const sps=FS2/RS,nm=Math.ceil((L+1)*sps)|1,h=[],cc=(nm-1)/2;let sm=0;
for(let i=0;i<nm;i++){h[i]=C0((i-cc)/sps+(L+1)/2);sm+=h[i];}
const mf=h.map(v=>Math.round(v/sm*65536));
const hb=[];let s2=0;function i0(x){let s=1,t=1;const q=x*x/4;for(let k=1;k<25;k++){t*=q/(k*k);s+=t;}return s;}
for(let i=0;i<15;i++){const m=i-7,x=2*i/14-1;hb[i]=(m===0?0.5:Math.sin(Math.PI*m/2)/(Math.PI*m))*i0(6*Math.sqrt(1-x*x))/i0(6);s2+=hb[i];}
const hbq=hb.map(v=>Math.round(v/s2*65536));
const qs=[];for(let i=0;i<=1024;i++)qs.push(Math.round(8191*Math.sin(Math.PI/2*i/1024)));
const L8=a=>{const o=[];for(let i=0;i<a.length;i+=12)o.push('        '+a.slice(i,i+12).join(', '));return o.join(',\n');};
let v=`--------------------------------------------------------------------------------
-- rx_coef_pkg — coefficients du récepteur (généré par gen_rx_pkg.js d'après la page 16)
--   HB   : demi-bande 15 coefficients (fenêtre de Kaiser β = 6), × 2¹⁶
--   MF   : impulsion C0 de Laurent (h = 1/2, BT 0,5, L = 4) à 21,4 MS/s, ${nm} coefficients, × 2¹⁶
--   QSIN : quart de sinus, 1 025 points, amplitude 8 191
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package rx_coef_pkg is
    type int_tab is array (natural range <>) of integer;
    constant HB : int_tab(0 to 14) := (
${L8(hbq)});
    constant MF_N : natural := ${nm};
    constant MF : int_tab(0 to ${nm-1}) := (
${L8(mf)});
    constant QSIN : int_tab(0 to 1024) := (
${L8(qs)});
end package rx_coef_pkg;
`;
require('fs').writeFileSync('rx_coef_pkg.vhd',v);
console.log('HB',hbq.join(' '));console.log('MF',mf.join(' '),'somme',mf.reduce((a,b)=>a+b));

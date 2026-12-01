--==============================================================================
--  Nom        : tb_front.vhd
--  Projet     : JPEG2DVB, récepteur GMSK (FI 10,7 MHz → HDMI), chantier R3a
--  Objet      : banc de la partie d'entrée : FI de fi.txt (gen_fi.js) → rx_ddc →
--               rx_sym → rx_eq ; écrit front.txt (np, milieu, instant, df_hz) et
--               d.txt (sortie de l'égaliseur, Q12), à comparer à ref.txt (r1.js)
--  Auteur     : Eric PERRET
--  Date       : 2026-12-01
--  Version    : 1.0
--  Plateforme : VHDL-2008, GHDL (llvm) ; analyse : rx_coef_pkg, rx_pkg, rx_ddc,
--               rx_fft, rx_sym, rx_eq, tb_front ; -gNECH = lignes de fi.txt
--  Licence    : CC BY-NC 4.0
--  Historique : 1.0  2026-12-01  cartouche (banc des essais du 2026-11-30)
--==============================================================================
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
entity tb_front is
    generic (NECH : natural := 400000);
end entity;
architecture sim of tb_front is
    signal clk : std_logic := '0';
    signal rst : std_logic := '1';
    signal ce : std_logic := '0';
    signal adc : signed(11 downto 0) := (others => '0');
    signal w : signed(31 downto 0);
    signal yi, yq : signed(15 downto 0);
    signal ys, ps : std_logic;
    signal pwr : unsigned(39 downto 0);
    signal mr, mi, ir, ii : signed(15 downto 0);
    signal qs, trk : std_logic;
    signal np : unsigned(15 downto 0);
    signal dfh : signed(31 downto 0);
    signal wpo : signed(39 downto 0);
    signal fin : boolean := false;
    signal dd : signed(15 downto 0); signal ds, mst : std_logic; signal mer : unsigned(39 downto 0);
begin
    clk <= not clk after 5.84 ns when not fin;
    u_ddc : entity work.rx_ddc port map (clk, rst, ce, adc, w, yi, yq, ys, pwr, ps);
    u_sym : entity work.rx_sym port map (clk, rst, '0', yi, yq, ys, w, mr, mi, ir, ii, qs, np, trk, dfh, wpo);
    u_eq : entity work.rx_eq port map (clk, rst, mr, mi, ir, ii, qs, np, dd, ds, mer, mst);
    process(clk)
        file o : text open write_mode is "d.txt";
        variable l : line;
    begin
        if rising_edge(clk) and ds = '1' then write(l, to_integer(dd)); writeline(o, l); end if;
    end process;
    process
        file f : text open read_mode is "fi.txt";
        variable l : line; variable v : integer;
    begin
        wait for 50 ns; wait until rising_edge(clk); rst <= '0';
        for n in 0 to NECH - 1 loop
            readline(f, l); read(l, v);
            wait until rising_edge(clk); adc <= to_signed(v, 12); ce <= '1';
            wait until rising_edge(clk); ce <= '0';
        end loop;
        fin <= true; wait;
    end process;
    process(clk)
        file o : text open write_mode is "front.txt";
        variable l : line;
    begin
        if rising_edge(clk) and qs = '1' then
            write(l, to_integer(np)); write(l, string'(" ")); write(l, to_integer(mr)); write(l, string'(" ")); write(l, to_integer(mi));
            write(l, string'(" ")); write(l, to_integer(ir)); write(l, string'(" ")); write(l, to_integer(ii));
            write(l, string'(" ")); write(l, to_integer(dfh)); writeline(o, l);
        end if;
    end process;
end architecture;

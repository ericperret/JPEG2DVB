--------------------------------------------------------------------------------
-- rx_eq — égaliseur fractionné T/2 (page 16) : 26 coefficients complexes, LMS
--   normalisé dirigé par la décision sur la partie réelle
--   E : couple (milieu, instant) Q12 par symbole (q_stb), nph
--   T : y = Σ fr·xr + fi·xi ; er = signe(y) − y ; adaptation au-delà de 3 000 symboles,
--       pas 0,02 puis 0,004 au-delà de 12 000, normalisé par la puissance du registre
--   S : d (Q12) vers le décodeur au-delà de 4 000 symboles (d_stb) ; mer_e (somme de
--       er², Q24, sur 4 096 symboles), mer_stb
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.rx_pkg.all;

entity rx_eq is
    port (
        clk   : in  std_logic;
        rst   : in  std_logic;
        q_mr, q_mi, q_ir, q_ii : in signed(15 downto 0);
        q_stb : in  std_logic;
        nph   : in  unsigned(15 downto 0);
        d     : out signed(15 downto 0);
        d_stb : out std_logic;
        mer_e : out unsigned(39 downto 0);
        mer_stb : out std_logic
    );
end entity rx_eq;

architecture rtl of rx_eq is
    constant NT : natural := 26;
    type x_tab is array (0 to NT - 1) of signed(15 downto 0);
    type f_tab is array (0 to NT - 1) of signed(25 downto 0);       -- Q24 ; le produit utilise les 18 bits de poids fort (Q16)
    signal xr, xi : x_tab := (others => (others => '0'));
    signal fr, fi : f_tab := (13 => to_signed(16777216, 26), others => (others => '0'));
    signal pw     : unsigned(39 downto 0) := (others => '0');
    signal ph     : natural range 0 to 15 := 0;
    signal acc    : signed(47 downto 0) := (others => '0');
    signal yr, er : signed(17 downto 0) := (others => '0');
    signal cs     : signed(31 downto 0) := (others => '0');
    signal me     : signed(33 downto 0) := (others => '0');
    signal rcp    : unsigned(23 downto 0) := (others => '0');
    signal dv_n   : unsigned(63 downto 0) := (others => '0');
    signal dv_d   : unsigned(39 downto 0) := (others => '0');
    signal dv_q   : unsigned(23 downto 0) := (others => '0');
    signal dv_c   : natural range 0 to 31 := 0;
    signal em     : unsigned(39 downto 0) := (others => '0');
    signal nm     : unsigned(11 downto 0) := (others => '0');
    signal np     : unsigned(15 downto 0) := (others => '0');
begin
    -- E : pw → T : division restaurante continue 2⁴⁸ / pw (24 pas) → S : rcp
    p_rcp : process(clk)
    begin
        if rising_edge(clk) then
            if dv_c = 0 then
                if pw /= 0 then dv_n <= shift_left(to_unsigned(1, 64), 48); dv_d <= pw; dv_q <= (others => '0'); dv_c <= 24; end if;
            else
                if dv_n >= shift_left(resize(dv_d, 64), dv_c - 1) then
                    dv_n <= dv_n - shift_left(resize(dv_d, 64), dv_c - 1); dv_q(dv_c - 1) <= '1';
                    if dv_c = 1 then rcp <= dv_q or to_unsigned(1, 24); end if;
                elsif dv_c = 1 then rcp <= dv_q;
                end if;
                dv_c <= dv_c - 1;
            end if;
        end if;
    end process;

    -- E : couple par symbole → T : filtrage (7 coefficients par cycle), erreur, adaptation → S : d
    p_eq : process(clk)
        variable a : signed(47 downto 0);
        variable j : natural;
        variable p2 : unsigned(39 downto 0);
        variable t : signed(47 downto 0);
        variable u : signed(63 downto 0);
        variable e2 : unsigned(39 downto 0);
    begin
        if rising_edge(clk) then
            d_stb <= '0'; mer_stb <= '0';
            if rst = '1' then
                ph <= 0; fr <= (13 => to_signed(16777216, 26), others => (others => '0')); fi <= (others => (others => '0'));
                xr <= (others => (others => '0')); xi <= (others => (others => '0')); pw <= (others => '0');
                em <= (others => '0'); nm <= (others => '0');
            else
                case ph is
                    when 0 =>
                        if q_stb = '1' then
                            xr <= xr(2 to NT - 1) & q_mr & q_ir; xi <= xi(2 to NT - 1) & q_mi & q_ii;
                            p2 := unsigned(resize(q_mr * q_mr, 40)) + unsigned(resize(q_mi * q_mi, 40))
                                + unsigned(resize(q_ir * q_ir, 40)) + unsigned(resize(q_ii * q_ii, 40));
                            pw <= pw + p2 - unsigned(resize(xr(0) * xr(0), 40)) - unsigned(resize(xi(0) * xi(0), 40))
                                - unsigned(resize(xr(1) * xr(1), 40)) - unsigned(resize(xi(1) * xi(1), 40));
                            np <= nph; acc <= (others => '0');
                            if nph >= NT then ph <= 1; end if;
                        end if;
                    when 1 | 2 | 3 | 4 =>
                        a := acc;
                        for i in 0 to 6 loop
                            j := (ph - 1) * 7 + i;
                            if j < NT then
                                a := a + resize(fr(j)(25 downto 8) * xr(j), 48) + resize(fi(j)(25 downto 8) * xi(j), 48);
                            end if;
                        end loop;
                        acc <= a; ph <= ph + 1;
                    when 5 =>
                        t := shift_right(acc, 16);
                        yr <= sat(t, 18);
                        if t >= 0 then er <= sat(4096 - t, 18); else er <= sat(-4096 - t, 18); end if;
                        if np > 4000 then d <= sat(t, 16); d_stb <= '1'; end if;
                        ph <= 6;
                    when 6 =>
                        if np < 12000 then me <= resize(er * to_signed(1311, 16), 34); else me <= resize(er * to_signed(262, 16), 34); end if;
                        if np > 6000 then
                            e2 := unsigned(resize(er * er, 40));
                            if nm = x"FFF" then mer_e <= em + e2; mer_stb <= '1'; em <= (others => '0');
                            else em <= em + e2; end if;
                            nm <= nm + 1;
                        end if;
                        ph <= 7;
                    when 7 =>
                        u := resize(me * signed('0' & rcp), 64);
                        cs <= resize(shift_right(u(58 downto 0), 30), 32);
                        if np > 3000 then ph <= 8; else ph <= 0; end if;
                    when 8 | 9 | 10 | 11 =>
                        for i in 0 to 6 loop
                            j := (ph - 8) * 7 + i;
                            if j < NT then
                                fr(j) <= sat(resize(fr(j), 34) + resize(shift_right(cs(17 downto 0) * xr(j) + 512, 10), 34), 26);
                                fi(j) <= sat(resize(fi(j), 34) + resize(shift_right(cs(17 downto 0) * xi(j) + 512, 10), 34), 26);
                            end if;
                        end loop;
                        if ph = 11 then ph <= 0; else ph <= ph + 1; end if;
                    when others => ph <= 0;
                end case;
            end if;
        end if;
    end process;
end architecture rtl;

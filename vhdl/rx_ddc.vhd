--------------------------------------------------------------------------------
-- rx_ddc — FI 10,7 MHz échantillonnée à 42,8 MS/s → bande de base à 21,4 MS/s
--   E : adc (12 bits, complément à deux) validé par ce_adc (un cycle sur deux de
--       clk = 85,6 MHz), w : incrément de phase de l'oscillateur de correction
--       (2³² = 2π par échantillon à 21,4 MS/s)
--   T : descente fe/4 (× (−j)ⁿ), demi-bande 15 coefficients et décimation 2 (la voie
--       I ne garde que le coefficient central, la voie Q les coefficients impairs),
--       oscillateur de correction, filtre adapté C0 (23 coefficients, symétriques)
--   S : y_i, y_q (16 bits) validés par y_stb (un cycle sur quatre) ; pwr : somme de
--       x² sur 65 536 échantillons du CAN (niveau FI), pwr_stb
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.rx_coef_pkg.all;
use work.rx_pkg.all;

entity rx_ddc is
    port (
        clk     : in  std_logic;
        rst     : in  std_logic;
        ce_adc  : in  std_logic;
        adc     : in  signed(11 downto 0);
        w       : in  signed(31 downto 0);
        y_i     : out signed(15 downto 0);
        y_q     : out signed(15 downto 0);
        y_stb   : out std_logic;
        pwr     : out unsigned(39 downto 0);
        pwr_stb : out std_logic
    );
end entity rx_ddc;

architecture rtl of rx_ddc is
    type s13_tab is array (0 to 14) of signed(12 downto 0);
    type s16_tab is array (0 to MF_N - 1) of signed(15 downto 0);
    signal bi, bq     : s13_tab := (others => (others => '0'));
    signal n          : unsigned(1 downto 0) := "00";
    signal hb_stb     : std_logic := '0';
    signal si, sq     : signed(15 downto 0) := (others => '0');
    signal ph         : unsigned(31 downto 0) := (others => '0');
    signal c, s       : signed(14 downto 0) := (others => '0');
    signal rot_stb    : std_logic := '0';
    signal ui, uq     : signed(15 downto 0) := (others => '0');
    signal mf_stb     : std_logic := '0';
    signal mfi, mfq   : s16_tab := (others => (others => '0'));
    signal sum_stb    : std_logic := '0';
    signal sum_d      : std_logic := '0';
    type p_tab is array (0 to 7) of signed(33 downto 0);
    signal pi, pq     : p_tab := (others => (others => '0'));
    signal acc        : unsigned(39 downto 0) := (others => '0');
    signal cnt        : unsigned(15 downto 0) := (others => '0');
begin
    -- E : échantillon CAN → T : mélange fe/4, registres de la demi-bande, I et Q aux
    -- instants pairs de sortie → S : si, sq (hb_stb)
    p_hb : process(clk)
        variable vi, vq : signed(12 downto 0);
        variable aq : signed(31 downto 0);
    begin
        if rising_edge(clk) then
            hb_stb <= '0';
            if rst = '1' then
                n <= "00"; bi <= (others => (others => '0')); bq <= (others => (others => '0'));
            elsif ce_adc = '1' then
                vi := (others => '0'); vq := (others => '0');
                case n is
                    when "00" => vi := resize(adc, 13);
                    when "01" => vq := -resize(adc, 13);
                    when "10" => vi := -resize(adc, 13);
                    when others => vq := resize(adc, 13);
                end case;
                bi <= vi & bi(0 to 13); bq <= vq & bq(0 to 13);
                n <= n + 1;
                if n(0) = '1' then hb_stb <= '1'; end if;      -- sortie après chaque échantillon d'indice impair
            end if;
            if hb_stb = '1' then
                -- bi(0) : plus récent ; centre = bi(7)
                si <= resize(shift_right(resize(bi(7), 14) * to_signed(HB(7), 18), 14), 16);
                aq := (resize(bq(6), 14) + resize(bq(8), 14)) * to_signed(HB(8), 18)
                    + (resize(bq(4), 14) + resize(bq(10), 14)) * to_signed(HB(10), 18)
                    + (resize(bq(2), 14) + resize(bq(12), 14)) * to_signed(HB(12), 18)
                    + (resize(bq(0), 14) + resize(bq(14), 14)) * to_signed(HB(14), 18);
                sq <= resize(shift_right(aq, 14), 16);
            end if;
        end if;
    end process;

    -- E : si, sq → T : rotation par e^{−j·ph}, ph += w → S : ui, uq
    p_rot : process(clk)
        variable a, b : signed(31 downto 0);
    begin
        if rising_edge(clk) then
            rot_stb <= '0'; mf_stb <= '0';
            -- étape 1 : sinus et cosinus de la phase courante
            if rst = '1' then
                ph <= (others => '0');
            elsif hb_stb = '1' then
                c <= cos12(ph(31 downto 20)); s <= sin12(ph(31 downto 20));
                ph <= ph + unsigned(w);
            end if;
            rot_stb <= hb_stb and not rst;
            if rot_stb = '1' then
                a := resize(si * c, 32) + resize(sq * s, 32);
                b := resize(sq * c, 32) - resize(si * s, 32);
                ui <= sat(shift_right(a, 13), 16); uq <= sat(shift_right(b, 13), 16);
                mf_stb <= '1';
            end if;
        end if;
    end process;

    -- E : ui, uq → T : filtre adapté C0 symétrique (repli, 8 produits par voie) → S : y_i, y_q
    p_mf : process(clk)
    begin
        if rising_edge(clk) then
            sum_stb <= '0';
            if mf_stb = '1' then
                mfi <= ui & mfi(0 to MF_N - 2); mfq <= uq & mfq(0 to MF_N - 2);
                sum_stb <= '1';
            end if;
            if sum_stb = '1' then
                for k in 0 to 7 loop               -- coefficients non nuls : rangs 4 à 18, centre 11
                    if k = 7 then
                        pi(k) <= resize(mfi(11) * to_signed(MF(11), 18), 34);
                        pq(k) <= resize(mfq(11) * to_signed(MF(11), 18), 34);
                    else
                        pi(k) <= resize((resize(mfi(4 + k), 17) + resize(mfi(18 - k), 17)) * to_signed(MF(4 + k), 17), 34);
                        pq(k) <= resize((resize(mfq(4 + k), 17) + resize(mfq(18 - k), 17)) * to_signed(MF(4 + k), 17), 34);
                    end if;
                end loop;
            end if;
        end if;
    end process;

    p_mfs : process(clk)
        variable ai, aq : signed(33 downto 0);
    begin
        if rising_edge(clk) then
            y_stb <= '0';
            sum_d <= sum_stb;
            if sum_d = '1' then
                ai := (others => '0'); aq := (others => '0');
                for k in 0 to 7 loop ai := ai + pi(k); aq := aq + pq(k); end loop;
                y_i <= sat(shift_right(ai, 16), 16); y_q <= sat(shift_right(aq, 16), 16);
                y_stb <= '1';
            end if;
        end if;
    end process;

    -- E : échantillons du CAN → T : somme de x² sur 65 536 échantillons → S : pwr
    p_pwr : process(clk)
    begin
        if rising_edge(clk) then
            pwr_stb <= '0';
            if rst = '1' then
                acc <= (others => '0'); cnt <= (others => '0');
            elsif ce_adc = '1' then
                if cnt = x"FFFF" then
                    pwr <= acc + unsigned(resize(adc * adc, 40)); pwr_stb <= '1'; acc <= (others => '0');
                else
                    acc <= acc + unsigned(resize(adc * adc, 40));
                end if;
                cnt <= cnt + 1;
            end if;
        end if;
    end process;
end architecture rtl;

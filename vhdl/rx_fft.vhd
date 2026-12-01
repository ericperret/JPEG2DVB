--------------------------------------------------------------------------------
-- rx_fft — estimation de fréquence en rythme libre (page 16) : (−1)^k·y_k² porte une
--   raie pure à 2·Δf ; FFT de 4 096 points de la voie « instant », puis de la voie
--   « milieu », puissances additionnées, recherche dans |2Δf| < 0,4·Rs, interpolation
--   parabolique sur les amplitudes
--   E : start (impulsion), d_ire/d_iim (instant), d_mre/d_mim (milieu), d_stb (un
--       couple par symbole, Q13, signe (−1)^k déjà appliqué)
--   T : chargement en ordre bit-inversé, FFT radix 2 en place (DIT, ÷ 2 par étage),
--       puissances de la voie instant gardées sur la plage de recherche, maximum,
--       interpolation parabolique
--   S : fr (raie en cases × 256, signée), fini (impulsion)
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.rx_pkg.all;

entity rx_fft is
    port (
        clk   : in  std_logic;
        rst   : in  std_logic;
        start : in  std_logic;
        d_ire, d_iim, d_mre, d_mim : in signed(15 downto 0);
        d_stb : in  std_logic;
        fr    : out signed(21 downto 0);
        fini  : out std_logic
    );
end entity rx_fft;

architecture rtl of rx_fft is
    constant N  : natural := 4096;
    constant LIM : natural := 819;                       -- ⌊0,2·N⌋
    type mem_t is array (0 to N - 1) of std_logic_vector(31 downto 0);
    signal mem : mem_t;
    type pmem_t is array (0 to 2047) of unsigned(31 downto 0);
    signal pmem : pmem_t;
    signal m_wa, m_ra : unsigned(11 downto 0) := (others => '0');
    signal m_wd, m_rd : std_logic_vector(31 downto 0) := (others => '0');
    signal m_we : std_logic := '0';
    signal p_wa, p_ra : unsigned(10 downto 0) := (others => '0');
    signal p_wd, p_rd : unsigned(31 downto 0) := (others => '0');
    signal p_we : std_logic := '0';

    type etat_t is (E_ATT, E_CHG, E_FFT, E_PUI, E_REC, E_INT, E_FIN);
    signal etat : etat_t := E_ATT;
    signal voie : std_logic := '0';                      -- 0 : instant, 1 : milieu
    signal nch  : unsigned(12 downto 0) := (others => '0');
    signal st   : natural range 0 to 12 := 1;            -- étage
    signal bf   : unsigned(10 downto 0) := (others => '0'); -- papillon dans l'étage
    signal ph   : natural range 0 to 15 := 0;             -- phase du papillon
    signal ia, ib : unsigned(11 downto 0) := (others => '0');
    signal ar, ai, br, bi : signed(15 downto 0) := (others => '0');
    signal tw   : unsigned(11 downto 0) := (others => '0');
    signal wc, ws : signed(14 downto 0) := (others => '0');
    signal tr, ti : signed(31 downto 0) := (others => '0');
    signal ki   : integer range -1024 to 1024 := 0;
    signal best : integer range -1024 to 1024 := 0;
    signal bv   : unsigned(32 downto 0) := (others => '0');
    signal y0, y1, y2 : unsigned(32 downto 0) := (others => '0');
    signal sq_x : unsigned(33 downto 0) := (others => '0');
    signal sq_r : unsigned(33 downto 0) := (others => '0');
    signal sq_b : unsigned(33 downto 0) := (others => '0');
    signal r0, r1, r2 : unsigned(16 downto 0) := (others => '0');
    signal num  : signed(24 downto 0) := (others => '0');
    signal den  : signed(24 downto 0) := (others => '0');
    signal q    : signed(21 downto 0) := (others => '0');
    signal cnt  : natural range 0 to 63 := 0;
    signal neg  : std_logic := '0';
    signal rem_r : unsigned(49 downto 0) := (others => '0');

    function bitrev(v : unsigned(11 downto 0)) return unsigned is
        variable r : unsigned(11 downto 0);
    begin
        for i in 0 to 11 loop r(i) := v(11 - i); end loop;
        return r;
    end function;
    function pw(x : std_logic_vector(31 downto 0)) return unsigned is
        variable re, im : signed(15 downto 0);
    begin
        re := signed(x(31 downto 16)); im := signed(x(15 downto 0));
        return resize(unsigned(re * re), 32) + resize(unsigned(im * im), 32);
    end function;
begin
    -- mémoires simple double accès (une écriture, une lecture synchrone)
    p_mem : process(clk)
    begin
        if rising_edge(clk) then
            if m_we = '1' then mem(to_integer(m_wa)) <= m_wd; end if;
            m_rd <= mem(to_integer(m_ra));
            if p_we = '1' then pmem(to_integer(p_wa)) <= p_wd; end if;
            p_rd <= pmem(to_integer(p_ra));
        end if;
    end process;

    -- E : start, échantillons → T : chargement, FFT, puissances, recherche, interpolation → S : fr, fini
    p_fsm : process(clk)
        variable span, half, grp, pos : unsigned(11 downto 0);
        variable sr, si, dr, di : signed(31 downto 0);
        variable idx : unsigned(11 downto 0);
        variable v : unsigned(32 downto 0);
        variable t : unsigned(33 downto 0);
        variable d : signed(25 downto 0);
    begin
        if rising_edge(clk) then
            m_we <= '0'; p_we <= '0'; fini <= '0';
            if rst = '1' then
                etat <= E_ATT;
            else
                case etat is
                    when E_ATT =>
                        if start = '1' then etat <= E_CHG; voie <= '0'; nch <= (others => '0'); end if;
                    when E_CHG =>                                  -- chargement bit-inversé
                        if d_stb = '1' then
                            m_wa <= bitrev(nch(11 downto 0)); m_we <= '1';
                            if voie = '0' then m_wd <= std_logic_vector(d_ire) & std_logic_vector(d_iim);
                            else m_wd <= std_logic_vector(d_mre) & std_logic_vector(d_mim); end if;
                            nch <= nch + 1;
                            if nch = N - 1 then etat <= E_FFT; st <= 1; bf <= (others => '0'); ph <= 0; end if;
                        end if;
                    when E_FFT =>                                  -- papillon : a ± b·W, ÷ 2
                        half := shift_left(to_unsigned(1, 12), st - 1);
                        grp := shift_right(resize(bf, 12), st - 1);
                        pos := resize(bf, 12) and (half - 1);
                        case ph is
                            when 0 =>
                                ia <= shift_left(grp, st) + pos; ib <= shift_left(grp, st) + pos + half;
                                m_ra <= shift_left(grp, st) + pos;
                                tw <= shift_left(pos, 12 - st);
                                ph <= 1;
                            when 1 =>
                                m_ra <= ib; ph <= 2;
                                wc <= cos12(tw); ws <= sin12(tw);
                            when 2 =>
                                ar <= signed(m_rd(31 downto 16)); ai <= signed(m_rd(15 downto 0)); ph <= 3;
                            when 3 =>
                                br <= signed(m_rd(31 downto 16)); bi <= signed(m_rd(15 downto 0)); ph <= 4;
                            when 4 =>                              -- t = b·(c − j·s)
                                tr <= resize(br * wc, 32) + resize(bi * ws, 32); ti <= resize(bi * wc, 32) - resize(br * ws, 32); ph <= 5;
                            when 5 =>
                                sr := shift_left(resize(ar, 32), 13) + tr; dr := shift_left(resize(ar, 32), 13) - tr;
                                si := shift_left(resize(ai, 32), 13) + ti; di := shift_left(resize(ai, 32), 13) - ti;
                                m_wa <= ia; m_we <= '1';
                                m_wd <= std_logic_vector(resize(shift_right(sr, 14), 16)) & std_logic_vector(resize(shift_right(si, 14), 16));
                                tr <= dr; ti <= di;
                                ph <= 6;
                            when others =>
                                m_wa <= ib; m_we <= '1';
                                m_wd <= std_logic_vector(resize(shift_right(tr, 14), 16)) & std_logic_vector(resize(shift_right(ti, 14), 16));
                                ph <= 0;
                                if bf = 2047 then
                                    bf <= (others => '0');
                                    if st = 12 then
                                        if voie = '0' then etat <= E_PUI; else etat <= E_REC; end if;
                                        ki <= -LIM + 1; ph <= 0;
                                    else st <= st + 1; end if;
                                else bf <= bf + 1; end if;
                        end case;
                    when E_PUI =>                                  -- puissances de la voie instant, cases −LIM..LIM
                        if ki <= LIM then
                            m_ra <= to_unsigned((ki + N) mod N, 12);
                        end if;
                        if ki >= -LIM + 3 then                     -- donnée lue deux cycles plus tôt
                            p_wa <= to_unsigned(ki - 2 + LIM, 11); p_wd <= pw(m_rd); p_we <= '1';
                        end if;
                        if ki = LIM + 1 then
                            etat <= E_CHG; voie <= '1'; nch <= (others => '0');
                        else ki <= ki + 1; end if;
                    when E_REC =>                                  -- maximum de P = Pinst + Pmilieu
                        if ki <= LIM then
                            m_ra <= to_unsigned((ki + N) mod N, 12); p_ra <= to_unsigned(ki + LIM, 11);
                        end if;
                        if ki >= -LIM + 4 and ki <= LIM then
                            v := resize(pw(m_rd), 33) + resize(p_rd, 33);
                            if ki = -LIM + 4 or v > bv then bv <= v; best <= ki - 2; end if;
                        end if;
                        if ki = LIM + 1 then etat <= E_INT; ph <= 0; cnt <= 0; else ki <= ki + 1; end if;
                    when E_INT =>                                  -- P(best−1), P(best+1), racines, parabole
                        case ph is
                            when 0 =>
                                m_ra <= to_unsigned((best - 1 + N) mod N, 12); p_ra <= to_unsigned(best - 1 + LIM, 11); ph <= 1;
                            when 1 =>
                                m_ra <= to_unsigned((best + 1 + N) mod N, 12); p_ra <= to_unsigned(best + 1 + LIM, 11); ph <= 2;
                            when 2 =>
                                y0 <= resize(pw(m_rd), 33) + resize(p_rd, 33); ph <= 3;
                            when 3 =>
                                y2 <= resize(pw(m_rd), 33) + resize(p_rd, 33); y1 <= bv;
                                sq_x <= resize(y0, 34); sq_r <= (others => '0'); sq_b <= shift_left(to_unsigned(1, 34), 32); cnt <= 0; ph <= 4;
                            when 4 | 5 | 6 =>                      -- racine entière (bit à bit)
                                if sq_b /= 0 then
                                    t := sq_r + sq_b;
                                    if sq_x >= t then
                                        sq_x <= sq_x - t; sq_r <= shift_right(sq_r, 1) + sq_b;
                                    else
                                        sq_r <= shift_right(sq_r, 1);
                                    end if;
                                    sq_b <= shift_right(sq_b, 2);
                                else
                                    if ph = 4 then r0 <= resize(sq_r, 17); sq_x <= resize(y1, 34);
                                    elsif ph = 5 then r1 <= resize(sq_r, 17); sq_x <= resize(y2, 34);
                                    else r2 <= resize(sq_r, 17); end if;
                                    sq_r <= (others => '0'); sq_b <= shift_left(to_unsigned(1, 34), 32);
                                    ph <= ph + 1;
                                end if;
                            when 7 =>                              -- fr = best + 0,5·(y0 − y2) / (y0 − 2·y1 + y2)
                                d := resize(signed('0' & r0), 26) - shift_left(resize(signed('0' & r1), 26), 1) + resize(signed('0' & r2), 26);
                                num <= resize(shift_left(resize(signed('0' & r0), 25) - resize(signed('0' & r2), 25), 7), 25);   -- ×0,5 ×256
                                den <= resize(d, 25);
                                if d = 0 then
                                    fr <= to_signed(best * 256, 22); fini <= '1'; etat <= E_ATT;
                                else
                                    ph <= 8;
                                end if;
                            when 8 =>                              -- division restaurante |num| / |den|, 16 pas
                                neg <= num(24) xor den(24);
                                rem_r <= resize(unsigned(abs(num)), 50);
                                sq_x <= resize(unsigned(abs(den)), 34);
                                q <= (others => '0'); cnt <= 15; ph <= 9;
                            when 9 =>
                                if rem_r >= shift_left(resize(sq_x, 50), cnt) then
                                    rem_r <= rem_r - shift_left(resize(sq_x, 50), cnt);
                                    q(cnt) <= '1';
                                end if;
                                if cnt = 0 then ph <= 10; else cnt <= cnt - 1; end if;
                            when others =>
                                if neg = '1' then fr <= to_signed(best * 256, 22) - q; else fr <= to_signed(best * 256, 22) + q; end if;
                                fini <= '1'; etat <= E_ATT;
                        end case;
                    when E_FIN =>
                        etat <= E_ATT;
                end case;
            end if;
        end if;
    end process;
end architecture rtl;

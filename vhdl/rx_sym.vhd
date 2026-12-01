--------------------------------------------------------------------------------
-- rx_sym — instants symbole (page 16, Recepteur.symbole)
--   E : y_i, y_q (filtre adapté, 21,4 MS/s, y_stb), relance (nouvelle acquisition)
--   T : interpolation cubique de Farrow (instant k et milieu k − ½), amplitude
--       moyenne et normalisation, dérotation (−j)^k et e^{−jπ(k−½)/2} ; acquisition :
--       FFT de (−1)^k·y_k² (rx_fft), correction de l'oscillateur ; poursuite : boucle
--       de phase dirigée par la décision (axe réel), rythme de Gardner
--   S : w (oscillateur de rx_ddc), couple (milieu, instant) dérotés Q12 vers
--       l'égaliseur (q_stb), nph (symboles depuis l'accrochage), df_hz (estimation
--       FFT), wp (fréquence de la boucle de phase, 2⁴⁰ = 2π par symbole)
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.rx_pkg.all;

entity rx_sym is
    port (
        clk     : in  std_logic;
        rst     : in  std_logic;
        relance : in  std_logic;
        y_i, y_q : in signed(15 downto 0);
        y_stb   : in  std_logic;
        w       : out signed(31 downto 0);
        q_mr, q_mi, q_ir, q_ii : out signed(15 downto 0);
        q_stb   : out std_logic;
        nph     : out unsigned(15 downto 0);
        poursuite : out std_logic;
        df_hz   : out signed(31 downto 0);
        wp_o    : out signed(39 downto 0)
    );
end entity rx_sym;

architecture rtl of rx_sym is
    constant SPS  : unsigned(47 downto 0) := x"00045BF86A31";   -- 4,359 26 échantillons, Q32
    constant SPS2 : unsigned(47 downto 0) := x"00022DFC3519";
    constant KP   : integer := 1330;   constant KI  : integer := 1362;      -- BnT 0,003
    constant KPA  : integer := 8666;   constant KIA : integer := 59169;     -- BnT 0,02 (acquisition)
    constant KPT  : integer := 13336;  constant KIT : integer := 10925;     -- rythme, BnT 0,004
    constant RLIM : integer := 958611249;                                    -- ±200 ppm, Q40
    constant C707 : integer := 23170;                                        -- cos(π/4) × 2¹⁵

    type y_tab is array (0 to 63) of signed(15 downto 0);
    signal yI, yQ : y_tab := (others => (others => '0'));
    signal ny     : unsigned(15 downto 0) := (others => '0');
    signal tk     : unsigned(47 downto 0) := shift_left(to_unsigned(40, 48), 32);   -- Q32, 16 bits entiers
    signal k      : unsigned(31 downto 0) := (others => '0');
    signal trk    : std_logic := '0';
    signal np     : unsigned(15 downto 0) := (others => '0');
    signal st     : natural range 0 to 15 := 0;

    -- Farrow : deux unités (voies I et Q), instant puis milieu en pipeline
    type f4 is array (0 to 3) of signed(17 downto 0);
    signal fa, fb, fc, fd : f4 := (others => (others => '0'));          -- 0, 1 : instant I, Q ; 2, 3 : milieu I, Q
    signal mu_i, mu_m : unsigned(15 downto 0) := (others => '0');
    signal c1, c2, c3, tt : f4 := (others => (others => '0'));
    signal o      : f4 := (others => (others => '0'));
    signal z      : f4 := (others => (others => '0'));
    signal wi, wq, vmi, vmq : signed(15 downto 0) := (others => '0');
    signal zi, zq, zm, zmq, zprec : signed(15 downto 0) := (others => '0');
    signal ep, eg : signed(15 downto 0) := (others => '0');
    signal th     : unsigned(31 downto 0) := (others => '0');
    signal wp     : signed(39 downto 0) := (others => '0');
    signal rint   : signed(47 downto 0) := (others => '0');
    signal cth, sth : signed(14 downto 0) := (others => '0');
    signal ww     : signed(31 downto 0) := (others => '0');

    -- amplitude : A·256 (moyenne de |o|), gain G = 2³² / (A·256)
    signal aq     : unsigned(27 downto 0) := (others => '0');
    signal g      : unsigned(24 downto 0) := to_unsigned(4096, 25);
    signal mag2   : unsigned(35 downto 0) := (others => '0');
    signal sq_go, sq_busy : std_logic := '0';
    signal sq_x   : unsigned(35 downto 0) := (others => '0');
    signal sq_r   : unsigned(35 downto 0) := (others => '0');
    signal sq_b   : unsigned(35 downto 0) := (others => '0');
    signal dv_n   : unsigned(57 downto 0) := (others => '0');
    signal dv_q   : unsigned(24 downto 0) := (others => '0');
    signal dv_c   : natural range 0 to 31 := 0;
    signal dv_d   : unsigned(27 downto 0) := (others => '0');

    -- acquisition de fréquence
    signal f_start, f_fini, f_stb : std_logic := '0';
    signal f_ir, f_ii, f_mr, f_mi : signed(15 downto 0) := (others => '0');
    signal f_fr   : signed(21 downto 0);
    signal f_att  : std_logic := '0';
    signal kc     : unsigned(15 downto 0) := (others => '0');

    function fsel(t : y_tab; b : unsigned(15 downto 0); d : integer) return signed is
    begin
        return resize(t(to_integer(b(5 downto 0) + to_unsigned(d mod 64, 6))), 18);
    end function;
begin
    w <= ww;
    nph <= np; poursuite <= trk; wp_o <= wp;

    u_fft : entity work.rx_fft port map (clk => clk, rst => rst, start => f_start, d_ire => f_ir, d_iim => f_ii,
        d_mre => f_mr, d_mim => f_mi, d_stb => f_stb, fr => f_fr, fini => f_fini);

    -- E : sorties du filtre adapté → T : tampon circulaire de 64 échantillons
    p_buf : process(clk)
    begin
        if rising_edge(clk) then
            if y_stb = '1' then
                yI(to_integer(ny(5 downto 0))) <= y_i; yQ(to_integer(ny(5 downto 0))) <= y_q; ny <= ny + 1;
            end if;
        end if;
    end process;

    -- E : |o|² (un par symbole) → T : racine entière bit à bit, moyenne A, division 2³² / A → S : g
    p_agc : process(clk)
        variable t : unsigned(35 downto 0);
        variable d : signed(29 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' or relance = '1' then
                sq_busy <= '0'; aq <= (others => '0'); g <= to_unsigned(4096, 25); dv_c <= 0;
            else
                if sq_go = '1' and sq_busy = '0' then
                    sq_busy <= '1'; sq_x <= mag2; sq_r <= (others => '0'); sq_b <= shift_left(to_unsigned(1, 36), 34);
                elsif sq_busy = '1' then
                    if sq_b /= 0 then
                        t := sq_r + sq_b;
                        if sq_x >= t then sq_x <= sq_x - t; sq_r <= shift_right(sq_r, 1) + sq_b;
                        else sq_r <= shift_right(sq_r, 1); end if;
                        sq_b <= shift_right(sq_b, 2);
                    else
                        sq_busy <= '0';                                  -- A ← A + 0,002·(|o| − A)
                        if aq = 0 then aq <= resize(shift_left(resize(sq_r, 28), 8), 28);
                        else
                            d := signed(resize(shift_left(resize(sq_r, 28), 8), 30)) - signed(resize(aq, 30));
                            aq <= resize(unsigned(signed(resize(aq, 30)) + resize(shift_right(d * to_signed(131, 9), 16), 30)), 28);
                        end if;
                    end if;
                end if;
                -- division restaurante continue : g = 2³² / aq
                if dv_c = 0 then
                    if aq > 255 then dv_n <= shift_left(to_unsigned(1, 58), 32); dv_d <= aq; dv_q <= (others => '0'); dv_c <= 25; end if;
                else
                    if dv_n >= shift_left(resize(dv_d, 58), dv_c - 1) then
                        dv_n <= dv_n - shift_left(resize(dv_d, 58), dv_c - 1); dv_q(dv_c - 1) <= '1';
                    end if;
                    if dv_c = 1 then g <= dv_q; end if;
                    dv_c <= dv_c - 1;
                end if;
                if dv_c = 1 then
                    if dv_n >= resize(dv_d, 58) then g <= dv_q or to_unsigned(1, 25); else g <= dv_q; end if;
                end if;
            end if;
        end if;
    end process;

    -- E : tampon, tk → T : un instant symbole (voir l'en-tête) → S : couples vers l'égaliseur
    p_sym : process(clk)
        variable tm : unsigned(47 downto 0);
        variable bi : unsigned(15 downto 0);
        variable x, y, a, b : signed(35 downto 0);
        variable p6 : signed(43 downto 0);
        variable r : unsigned(1 downto 0);
        variable e : signed(31 downto 0);
        variable kpv, kiv : integer;
        variable nr : signed(47 downto 0);
        variable sg : std_logic;
    begin
        if rising_edge(clk) then
            q_stb <= '0'; f_stb <= '0'; f_start <= '0'; sq_go <= '0';
            if rst = '1' or relance = '1' then
                st <= 0; tk <= shift_left(resize(ny, 48), 32) + shift_left(to_unsigned(40, 48), 32);
                k <= (others => '0'); trk <= '0'; np <= (others => '0'); th <= (others => '0'); wp <= (others => '0');
                rint <= (others => '0'); zprec <= (others => '0'); ww <= (others => '0'); f_att <= '0'; kc <= (others => '0');
                f_start <= '1';
            else
                if f_fini = '1' then                                    -- Δw = fr(Q8) · RS / (2·4096) / FS2 · 2³²
                    ww <= ww + resize(f_fr * to_signed(470, 11), 32);
                    df_hz <= resize(shift_right(f_fr * to_signed(599, 11), 8), 32);
                    trk <= '1'; np <= (others => '0');
                end if;
                case st is
                    when 0 =>                                            -- attente : tk + 2 < ny
                        bi := tk(47 downto 32);
                        if signed(ny - bi - 3) >= 0 then
                            tm := tk - SPS2;
                            fa(0) <= fsel(yI, bi, -1); fb(0) <= fsel(yI, bi, 0); fc(0) <= fsel(yI, bi, 1); fd(0) <= fsel(yI, bi, 2);
                            fa(1) <= fsel(yQ, bi, -1); fb(1) <= fsel(yQ, bi, 0); fc(1) <= fsel(yQ, bi, 1); fd(1) <= fsel(yQ, bi, 2);
                            fa(2) <= fsel(yI, tm(47 downto 32), -1); fb(2) <= fsel(yI, tm(47 downto 32), 0); fc(2) <= fsel(yI, tm(47 downto 32), 1); fd(2) <= fsel(yI, tm(47 downto 32), 2);
                            fa(3) <= fsel(yQ, tm(47 downto 32), -1); fb(3) <= fsel(yQ, tm(47 downto 32), 0); fc(3) <= fsel(yQ, tm(47 downto 32), 1); fd(3) <= fsel(yQ, tm(47 downto 32), 2);
                            mu_i <= tk(31 downto 16); mu_m <= tm(31 downto 16);
                            cth <= cos12(th(31 downto 20)); sth <= sin12(th(31 downto 20));
                            st <= 1;
                        end if;
                    when 1 =>                                            -- Farrow : c3 = (d − a)/6 + (b − c)/2, c2, c1
                        for j in 0 to 3 loop
                            x := resize(resize(fd(j) - fa(j), 18) * to_signed(10923, 18), 36);
                            c3(j) <= resize(shift_right(x, 16) + shift_right(resize(fb(j) - fc(j), 36), 1), 18);
                        end loop;
                        st <= 2;
                    when 2 =>
                        for j in 0 to 3 loop
                            c2(j) <= resize(shift_right(resize(fa(j) + fc(j), 19), 1) - fb(j), 18);
                        end loop;
                        st <= 3;
                    when 3 =>
                        for j in 0 to 3 loop
                            c1(j) <= fc(j) - fb(j) - c2(j) - c3(j);
                        end loop;
                        for j in 0 to 1 loop                             -- Horner, voie instant puis milieu (unités partagées)
                            tt(j) <= resize(c2(j) + resize(shift_right(c3(j) * signed('0' & mu_i), 16), 18), 18);
                        end loop;
                        st <= 4;
                    when 4 =>
                        for j in 0 to 1 loop
                            tt(j) <= resize(c1(j) + resize(shift_right(tt(j) * signed('0' & mu_i), 16), 18), 18);
                            tt(j + 2) <= resize(c2(j + 2) + resize(shift_right(c3(j + 2) * signed('0' & mu_m), 16), 18), 18);
                        end loop;
                        st <= 5;
                    when 5 =>
                        for j in 0 to 1 loop
                            o(j) <= sat(resize(fb(j), 19) + resize(shift_right(tt(j) * signed('0' & mu_i), 16), 19), 18);
                            tt(j + 2) <= resize(c1(j + 2) + resize(shift_right(tt(j + 2) * signed('0' & mu_m), 16), 18), 18);
                        end loop;
                        st <= 6;
                    when 6 =>
                        for j in 2 to 3 loop
                            o(j) <= sat(resize(fb(j), 19) + resize(shift_right(tt(j) * signed('0' & mu_m), 16), 19), 18);
                        end loop;
                        mag2 <= unsigned(resize(o(0) * o(0), 36)) + unsigned(resize(o(1) * o(1), 36)); sq_go <= '1';
                        st <= 7;
                    when 7 =>                                            -- normalisation z = o / A, Q12
                        for j in 0 to 3 loop
                            p6 := o(j) * signed('0' & g);
                            z(j) <= resize(sat(shift_right(p6, 12), 16), 18);
                        end loop;
                        st <= 8;
                    when 8 =>                                            -- dérotations
                        r := k(1 downto 0);
                        case r is
                            when "00" => wi <= resize(z(0), 16); wq <= resize(z(1), 16);
                            when "01" => wi <= resize(z(1), 16); wq <= resize(-z(0), 16);
                            when "10" => wi <= resize(-z(0), 16); wq <= resize(-z(1), 16);
                            when others => wi <= resize(-z(1), 16); wq <= resize(z(0), 16);
                        end case;
                        -- e^{−jπ(k−½)/2} : k ≡ 0 : +π/4, 1 : −π/4, 2 : −3π/4, 3 : +3π/4
                        case r is
                            when "00" => a := resize(z(2) - z(3), 36); b := resize(z(2) + z(3), 36);
                            when "01" => a := resize(z(2) + z(3), 36); b := resize(z(3) - z(2), 36);
                            when "10" => a := resize(z(3) - z(2), 36); b := resize(-z(2) - z(3), 36);
                            when others => a := resize(-z(2) - z(3), 36); b := resize(z(2) - z(3), 36);
                        end case;
                        vmi <= resize(shift_right(a * to_signed(C707, 17), 15), 16);
                        vmq <= resize(shift_right(b * to_signed(C707, 17), 15), 16);
                        if trk = '0' then st <= 12; else st <= 9; end if;
                    when 9 =>                                            -- boucle de phase : rotation par e^{−jθ}
                        x := resize(wi * cth, 36) + resize(wq * sth, 36); y := resize(wq * cth, 36) - resize(wi * sth, 36);
                        zi <= sat(shift_right(x, 13), 16); zq <= sat(shift_right(y, 13), 16);
                        x := resize(vmi * cth, 36) + resize(vmq * sth, 36); y := resize(vmq * cth, 36) - resize(vmi * sth, 36);
                        zm <= sat(shift_right(x, 13), 16); zmq <= sat(shift_right(y, 13), 16);
                        st <= 10;
                    when 10 =>                                           -- détecteurs de phase et de rythme
                        if zi(15) = '0' then ep <= zq; else ep <= -zq; end if;
                        e := shift_right(zm * (zprec - zi), 11);
                        if e > 4096 then eg <= to_signed(4096, 16); elsif e < -4096 then eg <= to_signed(-4096, 16); else eg <= resize(e, 16); end if;
                        st <= 11;
                    when 11 =>                                           -- filtres de boucle
                        if np < 3000 then kpv := KPA; kiv := KIA; else kpv := KP; kiv := KI; end if;
                        wp <= wp + resize(ep * to_signed(kiv, 17), 40);
                        th <= th + unsigned(resize(shift_right(wp + resize(ep * to_signed(kiv, 17), 40), 8), 32)) + unsigned(resize(ep * to_signed(kpv, 15), 32));
                        nr := rint + resize(eg * to_signed(KIT, 15), 48);
                        if nr > RLIM then nr := to_signed(RLIM, 48); elsif nr < -RLIM then nr := to_signed(-RLIM, 48); end if;
                        rint <= nr;
                        tk <= unsigned(signed(tk + SPS) + shift_right(nr, 8) + resize(eg * to_signed(KPT, 15), 48));
                        zprec <= zi;
                        if np /= x"FFFF" then np <= np + 1; end if;
                        q_mr <= zm; q_mi <= zmq; q_ir <= zi; q_ii <= zq; q_stb <= '1';
                        k <= k + 1; st <= 0;
                    when 12 =>                                           -- acquisition : (−1)^k·o², instant et milieu
                        sg := k(0);
                        x := resize(z(0) * z(0), 36) - resize(z(1) * z(1), 36); y := shift_left(resize(z(0) * z(1), 36), 1);
                        a := resize(z(2) * z(2), 36) - resize(z(3) * z(3), 36); b := shift_left(resize(z(2) * z(3), 36), 1);
                        if sg = '1' then x := -x; y := -y; a := -a; b := -b; end if;
                        f_ir <= sat(shift_right(x, 11), 16); f_ii <= sat(shift_right(y, 11), 16);
                        f_mr <= sat(shift_right(a, 11), 16); f_mi <= sat(shift_right(b, 11), 16);
                        if kc >= 200 then f_stb <= '1'; else kc <= kc + 1; end if;
                        tk <= tk + SPS; k <= k + 1; st <= 0;
                    when others => st <= 0;
                end case;
            end if;
        end if;
    end process;
end architecture rtl;

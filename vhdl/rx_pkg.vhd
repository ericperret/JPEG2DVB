--------------------------------------------------------------------------------
-- rx_pkg — types et fonctions du récepteur GMSK
--   GF(2⁸) (polynôme 0x11D, racines λ⁰ à λ¹⁵ comme la page 16), treillis conjoint
--   (convolutif K = 7 171 / 133 et codage différentiel du GMSK, 128 états), masque
--   de dispersion d'énergie (super-trame de 8 paquets), sinus par quart d'onde
--------------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.rx_coef_pkg.all;

package rx_pkg is
    subtype octet is std_logic_vector(7 downto 0);
    type octet_tab is array (natural range <>) of octet;
    type nat_tab is array (natural range <>) of natural;

    -- GF(2⁸)
    function gf_exp_tab return nat_tab;
    function gf_log_tab return nat_tab;
    constant GF_EXP : nat_tab(0 to 511);
    constant GF_LOG : nat_tab(0 to 255);
    function gf_mul(a, b : octet) return octet;
    function gf_mulc(a : octet; c : natural) return octet;     -- produit par une constante (réseau de XOR)

    -- treillis conjoint : branche k = ns·2 + cb → état précédent, signes de c1 (X) et c2 (Y)
    function par7(v : natural) return std_logic;
    function tr_pr return nat_tab;
    function tr_c1 return std_logic_vector;
    function tr_c2 return std_logic_vector;
    constant TR_P : nat_tab(0 to 255);
    constant TR_S1 : std_logic_vector(0 to 255);                -- '1' : c1 = +1
    constant TR_S2 : std_logic_vector(0 to 255);                -- '1' : c2 = +1
    -- successeurs : état p → (état suivant, rang de branche) pour u = 0, 1
    function tr_nx return nat_tab;
    constant TR_N : nat_tab(0 to 255);                          -- p·2 + u → branche k

    -- masque de dispersion d'énergie
    function masque_tab return octet_tab;
    constant MASQUE : octet_tab(0 to 8 * 188 - 1);

    -- sinus et cosinus (phase sur 12 bits, 4 096 = 2π), amplitude 8 191
    function sin12(p : unsigned(11 downto 0)) return signed;
    function cos12(p : unsigned(11 downto 0)) return signed;

    -- saturation
    function sat(v : signed; n : natural) return signed;
    function ham8(a, b : octet) return natural;
end package rx_pkg;

package body rx_pkg is
    function gf_exp_tab return nat_tab is
        variable t : nat_tab(0 to 511); variable x : natural := 1;
    begin
        for i in 0 to 254 loop
            t(i) := x; x := x * 2;
            if x >= 256 then x := to_integer(to_unsigned(x - 256, 8) xor to_unsigned(29, 8)); end if;
        end loop;
        for i in 255 to 511 loop t(i) := t(i - 255); end loop;
        return t;
    end function;
    function gf_log_tab return nat_tab is
        variable t : nat_tab(0 to 255) := (others => 0); variable e : nat_tab(0 to 511) := gf_exp_tab;
    begin
        for i in 0 to 254 loop t(e(i)) := i; end loop;
        return t;
    end function;
    constant GF_EXP : nat_tab(0 to 511) := gf_exp_tab;
    constant GF_LOG : nat_tab(0 to 255) := gf_log_tab;

    function gf_mul(a, b : octet) return octet is
        variable p : std_logic_vector(14 downto 0) := (others => '0');
    begin
        for i in 0 to 7 loop
            if b(i) = '1' then p(i + 7 downto i) := p(i + 7 downto i) xor a; end if;
        end loop;
        for i in 14 downto 8 loop
            if p(i) = '1' then p(i downto i - 8) := p(i downto i - 8) xor "100011101"; end if;
        end loop;
        return p(7 downto 0);
    end function;
    function gf_mulc(a : octet; c : natural) return octet is
    begin
        return gf_mul(a, std_logic_vector(to_unsigned(c, 8)));
    end function;

    function par7(v : natural) return std_logic is
        variable u : unsigned(6 downto 0) := to_unsigned(v mod 128, 7); variable r : std_logic := '0';
    begin
        for i in 0 to 6 loop r := r xor u(i); end loop;
        return r;
    end function;
    -- sv = u·64 + p6 ; X = parité(sv & 1111001b), Y = parité(sv & 1011011b) ; c = b·c_{k−1}
    function tr_pr return nat_tab is
        variable t : nat_tab(0 to 255); variable p6, u, sv, ns : natural; variable bx, by, c2, cp : integer;
    begin
        for ns6 in 0 to 63 loop
            for c2b in 0 to 1 loop
                ns := ns6 * 2 + c2b;
                for cb in 0 to 1 loop
                    p6 := (ns6 mod 32) * 2 + cb; u := ns6 / 32; sv := u * 64 + p6;
                    if par7(to_integer(to_unsigned(sv, 7) and "1111001")) = '1' then bx := 1; else bx := -1; end if;
                    if par7(to_integer(to_unsigned(sv, 7) and "1011011")) = '1' then by := 1; else by := -1; end if;
                    if c2b = 1 then c2 := 1; else c2 := -1; end if;
                    cp := c2 * bx * by;
                    if cp > 0 then t(ns * 2 + cb) := p6 * 2 + 1; else t(ns * 2 + cb) := p6 * 2; end if;
                end loop;
            end loop;
        end loop;
        return t;
    end function;
    function tr_c1 return std_logic_vector is
        variable t : std_logic_vector(0 to 255); variable p6, u, sv : natural; variable bx, by, c2, cp : integer;
    begin
        for ns6 in 0 to 63 loop
            for c2b in 0 to 1 loop
                for cb in 0 to 1 loop
                    p6 := (ns6 mod 32) * 2 + cb; u := ns6 / 32; sv := u * 64 + p6;
                    if par7(to_integer(to_unsigned(sv, 7) and "1111001")) = '1' then bx := 1; else bx := -1; end if;
                    if par7(to_integer(to_unsigned(sv, 7) and "1011011")) = '1' then by := 1; else by := -1; end if;
                    if c2b = 1 then c2 := 1; else c2 := -1; end if;
                    cp := c2 * bx * by;
                    if bx * cp > 0 then t((ns6 * 2 + c2b) * 2 + cb) := '1'; else t((ns6 * 2 + c2b) * 2 + cb) := '0'; end if;
                end loop;
            end loop;
        end loop;
        return t;
    end function;
    function tr_c2 return std_logic_vector is
        variable t : std_logic_vector(0 to 255);
    begin
        for k in 0 to 255 loop
            if ((k / 2) mod 2) = 1 then t(k) := '1'; else t(k) := '0'; end if;
        end loop;
        return t;
    end function;
    constant TR_P : nat_tab(0 to 255) := tr_pr;
    constant TR_S1 : std_logic_vector(0 to 255) := tr_c1;
    constant TR_S2 : std_logic_vector(0 to 255) := tr_c2;
    function tr_nx return nat_tab is
        variable t : nat_tab(0 to 255) := (others => 0); variable p : natural;
    begin
        for k in 0 to 255 loop
            p := TR_P(k);
            t(p * 2 + (k / 128)) := k;                       -- u = ns >> 6 = k >> 7
        end loop;
        return t;
    end function;
    constant TR_N : nat_tab(0 to 255) := tr_nx;

    function masque_tab return octet_tab is
        variable m : octet_tab(0 to 8 * 188 - 1) := (others => (others => '0'));
        variable r : std_logic_vector(14 downto 0) := "000000010101001";
        variable f : std_logic; variable b : octet;
    begin
        for p in 0 to 7 loop
            if p > 0 then
                for k in 0 to 7 loop f := r(13) xor r(14); r := r(13 downto 0) & f; end loop;
            end if;
            for j in 1 to 187 loop
                for k in 7 downto 0 loop f := r(13) xor r(14); r := r(13 downto 0) & f; b(k) := f; end loop;
                m(p * 188 + j) := b;
            end loop;
        end loop;
        return m;
    end function;
    constant MASQUE : octet_tab(0 to 8 * 188 - 1) := masque_tab;

    function sin12(p : unsigned(11 downto 0)) return signed is
        variable q : natural := to_integer(p(9 downto 0)); variable v : integer;
    begin
        case p(11 downto 10) is
            when "00" => v := QSIN(q);
            when "01" => v := QSIN(1024 - q);
            when "10" => v := -QSIN(q);
            when others => v := -QSIN(1024 - q);
        end case;
        return to_signed(v, 15);
    end function;
    function cos12(p : unsigned(11 downto 0)) return signed is
    begin
        return sin12(p + 1024);
    end function;

    function sat(v : signed; n : natural) return signed is
        variable MX, MN : signed(n - 1 downto 0);
    begin
        MX := (others => '1'); MX(n - 1) := '0'; MN := (others => '0'); MN(n - 1) := '1';
        if v > resize(MX, v'length) then return MX;
        elsif v < resize(MN, v'length) then return MN;
        else return resize(v, n); end if;
    end function;
    function ham8(a, b : octet) return natural is
        variable x : octet := a xor b; variable n : natural := 0;
    begin
        for i in 0 to 7 loop if x(i) = '1' then n := n + 1; end if; end loop;
        return n;
    end function;
end package body rx_pkg;

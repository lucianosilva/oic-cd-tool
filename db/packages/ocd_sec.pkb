create or replace package body ocd_sec as
  c_iterations constant pls_integer := 10000;

  procedure fail(p_code pls_integer, p_msg varchar2) is
  begin
    raise_application_error(p_code, p_msg);
  end;

  function current_username return varchar2 is
  begin
    return lower(coalesce(sys_context('APEX$SESSION', 'APP_USER'), sys_context('USERENV', 'CLIENT_IDENTIFIER')));
  end;

  function current_user_id return number is
    l_id number;
  begin
    select user_id into l_id from ocd_users where username = current_username and is_active = 'Y';
    return l_id;
  exception
    when no_data_found then fail(e_not_authorized, 'Sign in required.');
  end;

  function app_key return raw is
    l_key raw(64);
  begin
    select value into l_key from ocd_secrets where name = 'AES_KEY';
    return utl_raw.substr(l_key, 1, 32);
  exception
    when no_data_found then
      l_key := dbms_crypto.randombytes(32);
      insert into ocd_secrets (name, value) values ('AES_KEY', l_key);
      return l_key;
  end;

  -- AES-256-CBC with a random IV stored in front of the cipher text.
  function encrypt(p_clear blob) return blob is
    l_iv  raw(16) := dbms_crypto.randombytes(16);
    l_enc blob;
    l_out blob;
  begin
    if p_clear is null then return null; end if;
    dbms_lob.createtemporary(l_enc, true);
    dbms_crypto.encrypt(dst => l_enc, src => p_clear,
                        typ => dbms_crypto.encrypt_aes256 + dbms_crypto.chain_cbc + dbms_crypto.pad_pkcs5,
                        key => app_key, iv => l_iv);
    dbms_lob.createtemporary(l_out, true);
    dbms_lob.writeappend(l_out, 16, l_iv);
    dbms_lob.append(l_out, l_enc);
    return l_out;
  end;

  function decrypt(p_encrypted blob) return blob is
    l_iv   raw(16);
    l_body blob;
    l_out  blob;
  begin
    if p_encrypted is null then return null; end if;
    l_iv := dbms_lob.substr(p_encrypted, 16, 1);
    dbms_lob.createtemporary(l_body, true);
    dbms_lob.copy(l_body, p_encrypted, dbms_lob.getlength(p_encrypted) - 16, 1, 17);
    dbms_lob.createtemporary(l_out, true);
    dbms_crypto.decrypt(dst => l_out, src => l_body,
                        typ => dbms_crypto.encrypt_aes256 + dbms_crypto.chain_cbc + dbms_crypto.pad_pkcs5,
                        key => app_key, iv => l_iv);
    return l_out;
  end;

  function encrypt_text(p_clear varchar2) return raw is
    l_iv raw(16) := dbms_crypto.randombytes(16);
  begin
    if p_clear is null then return null; end if;
    return utl_raw.concat(l_iv, dbms_crypto.encrypt(utl_i18n.string_to_raw(p_clear, 'AL32UTF8'),
             dbms_crypto.encrypt_aes256 + dbms_crypto.chain_cbc + dbms_crypto.pad_pkcs5, app_key, l_iv));
  end;

  function decrypt_text(p_encrypted raw) return varchar2 is
  begin
    if p_encrypted is null then return null; end if;
    return utl_i18n.raw_to_char(dbms_crypto.decrypt(utl_raw.substr(p_encrypted, 17),
             dbms_crypto.encrypt_aes256 + dbms_crypto.chain_cbc + dbms_crypto.pad_pkcs5, app_key,
             utl_raw.substr(p_encrypted, 1, 16)), 'AL32UTF8');
  end;

  function sha256(p_data blob) return varchar2 is
  begin
    return lower(rawtohex(dbms_crypto.hash(p_data, dbms_crypto.hash_sh256)));
  end;

  function sha256_clob(p_data clob) return varchar2 is
  begin
    if p_data is null or dbms_lob.getlength(p_data) = 0 then
      return 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
    end if;
    return lower(rawtohex(dbms_crypto.hash(p_data, dbms_crypto.hash_sh256)));
  end;

  function hash_password(p_password varchar2, p_salt raw, p_iterations number) return raw is
    l_pwd  raw(2000) := utl_i18n.string_to_raw(p_password, 'AL32UTF8');
    l_u    raw(64);
    l_out  raw(64);
  begin
    -- PBKDF2-HMAC-SHA512, one block
    l_u := dbms_crypto.mac(utl_raw.concat(p_salt, hextoraw('00000001')), dbms_crypto.hmac_sh512, l_pwd);
    l_out := l_u;
    for i in 2 .. p_iterations loop
      l_u := dbms_crypto.mac(l_u, dbms_crypto.hmac_sh512, l_pwd);
      l_out := utl_raw.bit_xor(l_out, l_u);
    end loop;
    return l_out;
  end;

  procedure check_password_rules(p_password varchar2) is
  begin
    if p_password is null or length(p_password) < 10
       or not regexp_like(p_password, '[[:alpha:]]') or not regexp_like(p_password, '[[:digit:]]') then
      fail(e_invalid, 'Password needs at least 10 characters, with letters and numbers.');
    end if;
  end;

  function create_user(p_username varchar2, p_email varchar2, p_full_name varchar2, p_password varchar2,
                       p_is_platform_admin varchar2 default 'N', p_must_change varchar2 default 'Y') return number is
    l_salt raw(32) := dbms_crypto.randombytes(32);
    l_hash raw(64);
    l_id   number;
  begin
    if trim(p_username) is null or p_email is null or p_full_name is null then
      fail(e_invalid, 'Username, email and name are required.');
    end if;
    check_password_rules(p_password);
    l_hash := hash_password(p_password, l_salt, c_iterations);
    insert into ocd_users (username, email, full_name, password_salt, password_hash, password_iterations,
                           is_platform_admin, must_change_password)
    values (lower(trim(p_username)), trim(p_email), trim(p_full_name), l_salt, l_hash, c_iterations,
            p_is_platform_admin, p_must_change)
    returning user_id into l_id;
    return l_id;
  end;

  function needs_setup return boolean is
    l_n number;
  begin
    select count(*) into l_n from ocd_users;
    return l_n = 0;
  end;

  procedure first_setup(p_username varchar2, p_email varchar2, p_full_name varchar2, p_password varchar2,
                        p_org_code varchar2, p_org_name varchar2) is
    l_user number;
  begin
    lock table ocd_users in exclusive mode;
    if not needs_setup then fail(e_not_authorized, 'Setup was already done.'); end if;
    if trim(p_org_code) is null or trim(p_org_name) is null then
      fail(e_invalid, 'Organization code and name are required.');
    end if;
    l_user := create_user(p_username, p_email, p_full_name, p_password, 'Y', 'N');
    insert into ocd_organizations (code, name, created_by) values (upper(trim(p_org_code)), trim(p_org_name), l_user);
  end;

  function authenticate(p_username in varchar2, p_password in varchar2) return boolean is
    l_u ocd_users%rowtype;
    l_ok boolean;
    procedure register(p_success boolean) is
      pragma autonomous_transaction;
    begin
      update ocd_users
         set failed_logins = case when p_success then 0 else failed_logins + 1 end,
             locked_until  = case when not p_success and failed_logins + 1 >= 5
                                  then systimestamp + interval '15' minute end
       where user_id = l_u.user_id;
      commit;
    end;
  begin
    select * into l_u from ocd_users where username = lower(trim(p_username));
    if l_u.is_active = 'N' or l_u.locked_until > systimestamp or p_password is null then
      return false;
    end if;
    l_ok := hash_password(p_password, l_u.password_salt, l_u.password_iterations) = l_u.password_hash;
    register(l_ok);
    return l_ok;
  exception
    when no_data_found then return false;
  end;

  procedure store_password(p_user_id number, p_password varchar2, p_must_change varchar2) is
    l_salt raw(32) := dbms_crypto.randombytes(32);
    l_hash raw(64);
  begin
    check_password_rules(p_password);
    l_hash := hash_password(p_password, l_salt, c_iterations);
    update ocd_users set password_salt = l_salt, password_hash = l_hash, password_iterations = c_iterations,
           must_change_password = p_must_change, failed_logins = 0, locked_until = null
     where user_id = p_user_id;
  end;

  procedure change_password(p_old_password varchar2, p_new_password varchar2) is
    l_id number := current_user_id;
  begin
    if not authenticate(current_username, p_old_password) then
      fail(e_not_authorized, 'Current password is wrong.');
    end if;
    if p_old_password = p_new_password then fail(e_invalid, 'Choose a different password.'); end if;
    store_password(l_id, p_new_password, 'N');
    audit('PASSWORD_CHANGE');
  end;

  function is_platform_admin return boolean is
    l_n number;
  begin
    select count(*) into l_n from ocd_users
     where username = current_username and is_active = 'Y' and is_platform_admin = 'Y';
    return l_n > 0;
  end;

  -- Only for platform admins, or the package owner code that already authorized.
  procedure set_password(p_user_id number, p_new_password varchar2, p_must_change varchar2 default 'Y') is
  begin
    if not is_platform_admin then fail(e_not_authorized, 'Platform administrator required.'); end if;
    store_password(p_user_id, p_new_password, p_must_change);
    audit('PASSWORD_RESET', p_detail => 'user_id=' || p_user_id);
  end;

  function has_role(p_project_id number, p_roles varchar2) return boolean is
    l_n number;
  begin
    if is_platform_admin then return true; end if;
    select count(*) into l_n
      from ocd_project_members m
      join ocd_users u on u.user_id = m.user_id
     where u.username = current_username and u.is_active = 'Y' and m.project_id = p_project_id
       and instr(':' || p_roles || ':', ':' || m.role_code || ':') > 0;
    return l_n > 0;
  end;

  function has_role_yn(p_project_id number, p_roles varchar2) return varchar2 is
  begin
    return case when has_role(p_project_id, p_roles) then 'Y' else 'N' end;
  end;

  procedure assert_role(p_project_id number, p_roles varchar2) is
  begin
    if not has_role(p_project_id, p_roles) then
      fail(e_not_authorized, 'Your role does not allow this action (needs ' || replace(p_roles, ':', ' or ') || ').');
    end if;
  end;

  procedure assert_platform_admin is
  begin
    if not is_platform_admin then fail(e_not_authorized, 'Platform administrator required.'); end if;
  end;

  function can_manage_org_envs(p_org_id number) return boolean is
    l_n number;
  begin
    if is_platform_admin then return true; end if;
    select count(*) into l_n
      from ocd_project_members m
      join ocd_users u on u.user_id = m.user_id
      join ocd_projects p on p.project_id = m.project_id
     where u.username = current_username and u.is_active = 'Y' and p.org_id = p_org_id
       and m.role_code = 'PROJECT_ADMIN';
    return l_n > 0;
  end;

  procedure audit(p_action varchar2, p_project_id number default null, p_env_id number default null,
                  p_detail varchar2 default null) is
  begin
    insert into ocd_audit_log (user_id, username, action, project_id, env_id, detail)
    values ((select user_id from ocd_users where username = current_username), current_username,
            p_action, p_project_id, p_env_id, substr(p_detail, 1, 4000));
  end;
end ocd_sec;
/

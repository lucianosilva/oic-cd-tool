declare
  procedure t(b boolean, m varchar2) is begin if not nvl(b,false) then raise_application_error(-20999,'FAIL '||m); end if; dbms_output.put_line('ok '||m); end;
begin
  if ocd_sec.needs_setup then
    ocd_sec.first_setup('admin','admin@example.com','Admin','ChangeMe-12345','ACME','Acme');
    commit;
  end if;
  t(ocd_sec.authenticate('admin','ChangeMe-12345'), 'login');
  t(not ocd_sec.authenticate('admin','wrong-password'), 'bad password');
  t(utl_raw.cast_to_varchar2(dbms_lob.substr(ocd_sec.decrypt(ocd_sec.encrypt(to_blob(utl_raw.cast_to_raw('secret')))),100,1))='secret', 'blob crypto');
  t(ocd_sec.decrypt_text(ocd_sec.encrypt_text('abc'))='abc', 'text crypto');
  commit;
end;
/

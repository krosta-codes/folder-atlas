// sources: NativeAccount.swift
import Foundation
@main struct NativeAccountCheck {
    static func main() throws {
        typealias ID = KrostaIdentity
        precondition(ID.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        precondition((try? ID.endpoint(ID.issuer + ".evil.example/token")) == nil)
        let callback = URL(string: ID.callback + "?state=a&code=b")!
        precondition((try? ID.code(callback, state:"a")) == "b")
        precondition((try? ID.code(callback, state:"b")) == nil)
        let now = Date().timeIntervalSince1970
        let claims = ID.Claims(iss:ID.issuer,sub:"test",nonce:"test",aud:"client",name:nil,exp:now+60,iat:now,groups:["folder-atlas"])
        precondition((try? claims.role("client","test")) == "Member")
        precondition((try? claims.role("client","bad")) == nil)
        precondition((try? claims.role("wrong","test")) == nil)
        precondition((try? ID.verify("e30.e30.bad",keys:ID.Keys(keys:[]))) == nil)
        print("PASS PKCE challenge, identity endpoint pinning, callback state, claims and unsigned token rejection")
    }
}

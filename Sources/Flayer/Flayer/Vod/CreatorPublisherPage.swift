import Foundation

/// Non-rendering reader: extracts ONLY explicit alternate-feed declarations and, on separate consent,
/// a narrow publisher-provided JSON-LD metadata subset. No HTTP, scripts, anchors or article text.
struct CreatorPublisherPage {
    static let cap = 256 * 1024
    let alternate: URL?, uniqueAlternate: Bool
    let items: [CreatorFeedItem]
    private static let types = ["application/rss+xml","application/atom+xml","application/feed+json"]
    init(data: Data, page: URL, readIndex: Bool) throws {
        guard data.count <= Self.cap else { throw CreatorFeedError.tooLarge }
        guard String(data:data,encoding:.utf8) != nil, !data.contains(0) else { throw CreatorFeedError.unsupportedFeed }
        let b = Array(data), lower = b.map { (65...90).contains($0) ? $0+32 : $0 }
        func white(_ c: UInt8) -> Bool { [9,10,12,13,32].contains(c) }
        func alpha(_ c:UInt8) -> Bool { (97...122).contains(c) || (48...57).contains(c) || [45,58,95].contains(c) }
        func s(_ a:Int,_ z:Int) -> String { String(decoding:b[a..<z],as:UTF8.self) }
        func key(_ a:Int,_ z:Int) -> String { String(decoding:lower[a..<z],as:UTF8.self) }
        func at(_ p:Int,_ needle:[UInt8]) -> Bool { p+needle.count <= b.count && lower[p..<(p+needle.count)].elementsEqual(needle) }
        func after(_ needle:[UInt8],_ start:Int) -> Int? {
            var k=start; while k+needle.count <= b.count { if lower[k] == needle[0], at(k,needle) { return k }; k += 1 }; return nil
        }
        var i=0, tags=0, head=false, ended=false, document=false, base=page, sawBase=false
        var links:[String]=[], blocks:[Data]=[]
        while i < b.count {
            guard let open = b[i...].firstIndex(of:60) else { break }; i = open+1
            if at(i,Array("!--".utf8)) { guard let k=after(Array("-->".utf8),i+3) else { throw CreatorFeedError.unsupportedFeed }; i=k+3; continue }
            if at(i,Array("!doctype".utf8)) {
                guard let k=b[i...].prefix(512).firstIndex(of:62), key(i,k).split(whereSeparator:\.isWhitespace).map(String.init) == ["!doctype","html"] else { throw CreatorFeedError.unsupportedFeed }; i=k+1; continue
            }
            guard i < b.count else { break }
            let closing = b[i] == 47; if closing { i+=1 }
            let start=i; while i < b.count && alpha(lower[i]) { i+=1 }; if i == start { continue }
            tags+=1; guard tags<=8192 else { throw CreatorFeedError.tooLarge }
            let name=key(start,i); var attrs:[String:String]=[:], foundEnd=false
            while i < b.count {
                if white(b[i]) || b[i] == 47 { i+=1; continue }
                if b[i] == 62 { i+=1; foundEnd=true; break }
                let a=i; while i < b.count && !white(b[i]) && ![47,61,62].contains(b[i]) { i+=1 }
                guard i>a, i-a <= 128, attrs.count < 64 else { throw CreatorFeedError.unsupportedFeed }
                let attr=key(a,i); while i<b.count && white(b[i]) { i+=1 }; var value=""
                if i<b.count && b[i] == 61 {
                    i+=1; while i<b.count && white(b[i]) { i+=1 }; guard i<b.count else { throw CreatorFeedError.unsupportedFeed }
                    if [34,39].contains(b[i]) { let quote=b[i]; i+=1; guard let end=b[i...].firstIndex(of:quote), end-i<=8192 else { throw CreatorFeedError.unsupportedFeed }; value=s(i,end);i=end+1 }
                    else { let z=i; while i<b.count && !white(b[i]) && b[i] != 62 { i+=1 }; guard i-z<=8192 else { throw CreatorFeedError.tooLarge };value=s(z,i) }
                }
                guard attrs[attr] == nil else { throw CreatorFeedError.unsupportedFeed }
                attrs[attr]=value
            }
            guard foundEnd else { throw CreatorFeedError.unsupportedFeed }
            if closing { if name=="head" { head=false;ended=true }; continue }
            if ["meta","link","base"].contains(name),
               ["name","http-equiv","rel","type","href"].contains(where:{ attrs[$0]?.contains("&") == true }) {
                // Unknown HTML5 character references in policy/URL attributes: never reinterpret them.
                throw CreatorFeedError.unsupportedFeed
            }
            if name=="html" { document=true }
            if name=="head" && !ended { head=true;document=true }
            if name=="body" { ended=true;head=false;document=true }
            // Do not guess whether a sign-in form or auto-redirect is intended to be public.
            if name=="form" || (name=="meta" && attrs["http-equiv"]?.lowercased()=="refresh") { throw CreatorFeedError.accessDenied }
            if name=="meta", let n=attrs["name"]?.lowercased(), ["robots","flayerfeed"].contains(n),
               CreatorPublicURL.forbids(attrs["content"]) { throw CreatorFeedError.robotsDenied }
            if name=="base", head, !sawBase, let raw=attrs["href"] {
                sawBase=true; guard let u=CreatorPublicURL.clean(raw,base:page,origin:page) else { throw CreatorFeedError.authorizationRequired };base=u
            }
            if name=="link", head, !ended, let rel=attrs["rel"]?.lowercased().split(whereSeparator:\.isWhitespace),
               rel.contains("alternate"), !rel.contains("stylesheet"), Self.types.contains(CreatorPublicURL.mime(attrs["type"])),
               let value=attrs["href"], links.count<64 { links.append(value) }
            if ["script","style","title","textarea","noscript","template","iframe","xmp","svg","math","noframes","noembed","plaintext"].contains(name) {
                let needle=Array(("</"+name).utf8); var pos=i
                while true {
                    guard let end=after(needle,pos) else { throw CreatorFeedError.unsupportedFeed }
                    let tail=end+needle.count
                    if tail<b.count && (white(b[tail]) || b[tail]==62) {
                        guard let finish=b[tail...].prefix(256).firstIndex(of:62) else { throw CreatorFeedError.unsupportedFeed }
                        if ["template","svg","math","noscript"].contains(name), let nested=after(Array(("<"+name).utf8),i), nested<end { throw CreatorFeedError.unsupportedFeed }
                        if name=="script", readIndex, attrs["src"] == nil, CreatorPublicURL.mime(attrs["type"])=="application/ld+json" {
                            guard blocks.count<12, end-i<=64*1024 else { throw CreatorFeedError.tooLarge };blocks.append(Data(b[i..<end]))
                        }
                        i=finish+1; break
                    };pos=tail
                }
            }
        }
        guard document else { throw CreatorFeedError.unsupportedFeed }
        let candidates = links.compactMap { CreatorPublicURL.clean($0,base:base,origin:page) }
        alternate=candidates.first;uniqueAlternate=Set(candidates.map(CreatorFeedInput.addressKey)).count==1
        let dates=CreatorSourceAdapters.Dates();var seen=Set<String>(), output:[CreatorFeedItem]=[]
        for block in blocks {
            guard let object = try CreatorSourceAdapters.object(block,cap:64*1024,depth:20) as? [String:Any],
                  let context=object["@context"] as? String, ["https://schema.org","https://schema.org/","http://schema.org","http://schema.org/"].contains(context),
                  let t=object["@type"] as? String else { continue }
            func available(_ row:[String:Any]) -> Bool {
                guard let flag=row["isAccessibleForFree"] else { return true }
                return (flag as? Bool) == true || (flag as? String)?.lowercased()=="true"
            }
            guard available(object) else { throw CreatorFeedError.accessDenied }
            func add(_ row:[String:Any],defaultURL:String?=nil) throws {
                guard row["@context"] == nil || row["@context"] as? String == context else { return }
                guard available(row) else { throw CreatorFeedError.accessDenied }
                let title = row["headline"] as? String ?? row["name"] as? String
                guard let title, !title.isEmpty, let raw=(row["url"] as? String ?? defaultURL),
                      let u=CreatorPublicURL.clean(raw,base:base,origin:page) else { return }
                let id=CreatorFeedInput.hash("url:"+u.absoluteString)
                guard seen.insert(id).inserted else { return }
                guard output.count<128 else { throw CreatorFeedError.tooLarge }
                output.append(.init(id:id,title:CreatorSourceAdapters.safeTitle(title),date:dates.parse(row["datePublished"] as? String),original:u,media:nil))
            }
            if t=="Article" { try add(object,defaultURL:page.absoluteString) }
            else if t=="ItemList", let rows=object["itemListElement"] as? [[String:Any]] {
                guard rows.count <= 128 else { throw CreatorFeedError.tooLarge }
                for row in rows {
                    guard row["@context"] == nil, available(row), let kind=row["@type"] as? String else { continue }
                    if kind=="Article" { try add(row) }
                    else if kind=="ListItem" {
                        if let item=row["item"] as? [String:Any], item["@type"] as? String == "Article" { try add(item) }
                        else { try add(row,defaultURL:row["item"] as? String) }
                    }
                }
            }
        }
        items=output
    }
}

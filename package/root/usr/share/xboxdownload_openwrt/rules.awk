# Parse only signed data. Never interpolate a field into a command.
function host(h,    a,n,i) {
    n=split(h,a,"[.]")
    if (length(h)>253 || n<2 || h !~ /[a-z]$/) return 0
    for(i=1;i<=n;i++)
        if (length(a[i])>63 || a[i] !~ /^[a-z0-9-]+$/ || a[i] ~ /^-|-$/) return 0
    return 1
}
function fail() { bad=1; exit 1 }
NR==1 {
    if (NF!=2 || $1!="xbox-rules-v1" || $2 !~ /^[1-9][0-9]*$/ || length($2)>10) fail()
    print $2 > (out "/version")
    next
}
NF!=3 || length($0)>2048 || NR>200 { fail() }
$1=="R" {
    if (!host($2) || !host($3) || from[$2]++ || ++nr>254) fail()
    if ($2=="assets1.xboxlive.com" && $3!="assets1.xboxlive.cn") fail()
    if ($3 ~ /[.]xboxlive[.]cn$/) {
        if ($3 !~ /^(assets[12]|dlassets2?|d[12])[.]xboxlive[.]cn$/) fail()
        if (!direct[$3]++) print $3 > (out "/direct")
    } else if ($3!="blzddist1-a.akamaihd.net") fail()
    target[$3]=1
    print $2,$3 > (out "/domains")
    next
}
$1=="C" {
    if ($2 !~ /^(main2?|legacy2?|app|ps|ns|ea|battle)_ip$/ || group[$2]++) fail()
    n=split($3,a,",")
    for(i=1;i<=n;i++) if(!host(a[i]) || cdn[a[i]]++) fail()
    print $2,$3 > (out "/cdn-hosts")
    nc++
    next
}
$1=="S" {
    if ($2 !~ /^(main-(default|halo|forza|gears)|legacy|global|ps|ns|ea|app)$/ || sample[$2]++) fail()
    if ($2=="app") {
        if (length($3)!=36 || $3 !~ /^[0-9a-f-]+$/) fail()
    } else if ($3 !~ /^\/[a-zA-Z0-9._%+\/-]+$/ || index($3,"..") || index($3,"//")) fail()
    print $2,$3 > (out "/samples")
    ns++
    next
}
{ fail() }
END {
    if (bad || nc!=9 || ns!=10 || !from["assets1.xboxlive.com"] || !direct["assets1.xboxlive.cn"]) exit 1
    for(h in target) if (!cdn[h] || from[h]) exit 1
}

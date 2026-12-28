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
    if (NF!=2 || $1 !~ /^xbox-rules-v[123]$/ || $2 !~ /^[1-9][0-9]*$/ || length($2)>10) fail()
    v2=($1!="xbox-rules-v1")
    v3=($1=="xbox-rules-v3")
    print $2 > (out "/version")
    next
}
length($0)>2048 || NR>200 || NF!=($1=="V" ? 4 : ($1=="A" ? 5 : 3)) { fail() }
v3 && $1=="A" {
    # Only literal names. No shell fragments, nft commands or remote regular expressions.
    if ($2!="uu" || accelerator[$2]++ || length($3)>15 || $3 !~ /^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/ ||
        length($4)<4 || length($4)>48 || $4 !~ /^[a-zA-Z][a-zA-Z0-9_]*_$/) fail()
    n=split($5,a,",")
    if (n<1 || n>8) fail()
    for (i=1;i<=n;i++)
        if (length(a[i])>32 || a[i] !~ /^_[a-zA-Z0-9_]+$/ || suffix[a[i]]++) fail()
    print $2,$3,$4,$5 > (out "/accelerators")
    next
}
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
    for(i=1;i<=n;i++) {
        if(!host(a[i]) || cdn[a[i]]) fail()
        cdn[a[i]]=$2
    }
    print $2,$3 > (out "/cdn-hosts")
    nc++
    next
}
v2 && $1=="B" {
    if ($2 !~ /^(5[.]xb[.]delivery[.]microsoft[.]com|assets1[.]xboxlive[.]com[.]edgesuite[.]net|cl-glcb907925[.]gcdn[.]co|fg[.]microsoft[.]map[.]fastly[.]net)$/ ||
        $3!="0.0.0.0" || blocked[$2]++) fail()
    print $2 > (out "/blocked")
    next
}
v2 && $1=="V" {
    if ($2 !~ /^assets-srvs([.]xboxlive[.]com|-net[.]trafficmanager[.]net|-(apac|na)[.]delivery[.]microsoft[.]com)$/ ||
        srv[$2]++ || $3 !~ /^(assets[12]|d[12]|xvcf[12])[.]xboxlive[.](com|cn)$/ ||
        $4 !~ /^[1-9][0-9]*$/ || $4+0>65535) fail()
    print $2,$3,$4 > (out "/srv")
    srv_target[$3]=1
    nv++
    next
}
$1=="S" {
    if ($2 !~ /^(main2?-(default|halo|forza|gears)|legacy2?|global|ps|ns|ea|app)$/ ||
        (!v2 && $2 ~ /^(main2-|legacy2$)/) || sample[$2]++) fail()
    if ($2=="app") {
        if (length($3)!=36 || $3 !~ /^[0-9a-f-]+$/) fail()
    } else {
        path=$3
        if (v2) {
            slash=index($3,"/")
            h=substr($3,1,slash-1)
            if (!host(h)) fail()
            path=substr($3,slash)
            key=$2
            sub(/-.*/,"",key)
            if (sample_host[key] && sample_host[key]!=h) fail()
            sample_host[key]=h
        }
        if (path !~ /^\/[a-zA-Z0-9._%+\/-]+$/ || index(path,"..") || index(path,"//")) fail()
    }
    print $2,$3 > (out "/samples")
    ns++
    next
}
{ fail() }
END {
    if (bad || (v3 && !accelerator["uu"]) || nc!=9 || ns!=(v2 ? 15 : 10) || !from["assets1.xboxlive.com"] || !direct["assets1.xboxlive.cn"]) exit 1
    for(h in target) if (!cdn[h] || from[h]) exit 1
    if (v2) {
        if (nv!=4) exit 1
        for(h in blocked) if (from[h] || cdn[h]) exit 1
        for(h in srv_target) {
            if (h ~ /[.]com$/ ? !from[h] : cdn[h] !~ /^main2?_ip$/) exit 1
        }
        for(key in sample_host) {
            h=sample_host[key]
            if (key=="global" ? (!from[h] || h !~ /[.]xboxlive[.]com$/) : cdn[h]!=key "_ip") exit 1
        }
        # An empty block list is a valid, signed policy.
        printf "%s","" > (out "/blocked")
    }
}

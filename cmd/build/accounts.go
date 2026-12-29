package main

import (
	"fmt"
	"strconv"
	"strings"
)

// The system accounts of a new data volume. As on macOS, the directory service reads its records from dslocal, one
// file per record, and /etc/passwd and /etc/group list the same accounts for tools that read them directly.

const dslocalPath = "private/var/db/dslocal/nodes/Default"

type user struct {
	name     string
	aliases  []string
	uid      int
	gid      int
	realName string
	home     string
	shell    string
}

type group struct {
	name     string
	gid      int
	realName string
	users    []string
	nested   []string
}

var users = []user{
	{"nobody", nil, -2, -2, "Unprivileged User", "/var/empty", "/usr/bin/false"},
	{"root", nil, 0, 0, "System Administrator", "/var/root", "/bin/sh"},
	{"daemon", nil, 1, 1, "System Services", "/var/root", "/usr/bin/false"},
	{"_sshd", []string{"sshd"}, 75, 75, "sshd Privilege separation", "/var/empty", "/usr/bin/false"},
	// The packages of Xcode start daemons as this user.
	{"_usbmuxd", nil, 213, 213, "iPhone OS Device Helper", "/var/db/lockdown", "/usr/bin/false"},
	{"_nsurlsessiond", nil, 242, 242, "NSURLSession Daemon", "/var/db/nsurlsessiond", "/usr/bin/false"},
}

var groups = []group{
	{"nobody", -2, "Unprivileged Group", nil, nil},
	{"nogroup", -1, "Unprivileged Group", nil, nil},
	{"wheel", 0, "System Group", []string{"root"}, nil},
	{"daemon", 1, "Daemon", []string{"root"}, nil},
	{"kmem", 2, "Kernel Memory", []string{"root"}, nil},
	{"sys", 3, "System Group", []string{"root"}, nil},
	{"tty", 4, "TTY Group", []string{"root"}, nil},
	{"operator", 5, "Operator Group", []string{"root"}, nil},
	{"mail", 6, "Mail Group", nil, nil},
	{"everyone", 12, "Everyone", nil, nil},
	{"staff", 20, "Staff", []string{"root"}, nil},
	{"localaccounts", 61, "Local Accounts", nil, nil},
	{"_sshd", 75, "SSH Users", nil, nil},
	{"admin", 80, "Administrators", []string{"root"}, nil},
	{"_developer", 204, "Developer Tools", nil, []string{"admin"}},
	{"_usbmuxd", 213, "iPhone OS Device Helper", nil, nil},
	{"_nsurlsessiond", 242, "NSURLSession Daemon", nil, nil},
}

func userUUID(uid int) string {
	return fmt.Sprintf("FFFFEEEE-DDDD-CCCC-BBBB-AAAA%08X", uint32(uid))
}

func groupUUID(gid int) string {
	return fmt.Sprintf("ABCDEFAB-CDEF-ABCD-EFAB-CDEF%08X", uint32(gid))
}

func accountFiles() map[string][]byte {
	files := make(map[string][]byte)
	header := func(title string) []string {
		return []string{
			"##", "# " + title + " Database", "#",
			"# Note that this file is consulted directly only when the system is running",
			"# in single-user mode.  At other times this information is provided by",
			"# Open Directory.", "##",
		}
	}
	passwd := header("User")
	uids := make(map[string]int)
	for _, u := range users {
		uids[u.name] = u.uid
		passwd = append(passwd, strings.Join([]string{
			u.name, "*", strconv.Itoa(u.uid), strconv.Itoa(u.gid), u.realName, u.home, u.shell,
		}, ":"))
		files[dslocalPath+"/users/"+u.name+".plist"] = recordPlist([][2]any{
			{"generateduid", []string{userUUID(u.uid)}},
			{"gid", []string{strconv.Itoa(u.gid)}},
			{"home", []string{u.home}},
			{"name", append([]string{u.name}, u.aliases...)},
			{"passwd", []string{"*"}},
			{"realname", []string{u.realName}},
			{"shell", []string{u.shell}},
			{"uid", []string{strconv.Itoa(u.uid)}},
		})
	}
	group := header("Group")
	gids := make(map[string]int)
	for _, g := range groups {
		gids[g.name] = g.gid
	}
	for _, g := range groups {
		group = append(group, g.name+":*:"+strconv.Itoa(g.gid)+":"+strings.Join(g.users, ","))
		record := [][2]any{
			{"generateduid", []string{groupUUID(g.gid)}},
			{"gid", []string{strconv.Itoa(g.gid)}},
		}
		if len(g.users) > 0 {
			var members []string
			for _, name := range g.users {
				members = append(members, userUUID(uids[name]))
			}
			record = append(record, [2]any{"groupmembers", members})
		}
		record = append(record, [2]any{"name", []string{g.name}})
		if len(g.nested) > 0 {
			var nested []string
			for _, name := range g.nested {
				nested = append(nested, groupUUID(gids[name]))
			}
			record = append(record, [2]any{"nestedgroups", nested})
		}
		record = append(record, [2]any{"passwd", []string{"*"}}, [2]any{"realname", []string{g.realName}})
		if len(g.users) > 0 {
			record = append(record, [2]any{"users", g.users})
		}
		files[dslocalPath+"/groups/"+g.name+".plist"] = recordPlist(record)
	}
	files["private/etc/passwd"] = []byte(strings.Join(passwd, "\n") + "\n")
	files["private/etc/group"] = []byte(strings.Join(group, "\n") + "\n")
	return files
}

// recordPlist writes a dslocal record: a dictionary whose values are arrays of strings.
func recordPlist(attributes [][2]any) []byte {
	var builder strings.Builder
	builder.WriteString(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
`)
	for _, attribute := range attributes {
		builder.WriteString("\t<key>" + attribute[0].(string) + "</key>\n\t<array>\n")
		for _, value := range attribute[1].([]string) {
			builder.WriteString("\t\t<string>" + xmlEscape(value) + "</string>\n")
		}
		builder.WriteString("\t</array>\n")
	}
	builder.WriteString("</dict>\n</plist>\n")
	return []byte(builder.String())
}

func xmlEscape(value string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(value)
}

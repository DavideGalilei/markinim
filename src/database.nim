import
  std / [os, oids, options, strutils],
  norm / model,
  norm / pragmas,
  norm / sqlite

type
  User* {.tableName: "users".} = ref object of Model
    userId* {.unique.}: int64
    admin*: bool
    banned*: bool
    consented*: bool

  Chat* {.tableName: "chats".} = ref object of Model
    chatId* {.unique.}: int64
    enabled*: bool
    percentage*: float64

    premium*: bool
    banned*: bool

    blockLinks*: bool
    blockUsernames*: bool
    keepSfw*: bool # [BETA]
    #    https://www.surgehq.ai/blog/the-obscenity-list-surge
    # -> https://www.kaggle.com/nicapotato/bad-bad-words
    #    https://www.cs.cmu.edu/~biglou/resources/bad-words.txt

    markovDisabled*: bool
    quotesDisabled*: bool
    pollsDisabled*: bool

  Session* {.tableName: "sessions".} = ref object of Model
    name*: string
    uuid* {.unique.}: string
    chat* {.onDelete: "CASCADE".}: Chat
    isDefault*: bool
    learningPaused*: bool

    owoify*: int
    emojipasta*: bool
    caseSensitive*: bool
    alwaysReply*: bool
    randomReplies*: bool

  Message* {.tableName: "messages".} = ref object of Model
    session* {.onDelete: "CASCADE".}: Session
    sender*: User
    text*: string


template inTransaction(conn: DbConn, query: string) =
  conn.transaction:
    discard conn.tryExec(sql(query))

proc migrateFractionalPercentages(conn: DbConn) =
  let percentageType = conn.getValue(
    string,
    sql"SELECT type FROM pragma_table_info('chats') WHERE name = 'percentage'",
  )
  if percentageType.isNone or percentageType.get.toUpperAscii in ["FLOAT", "REAL", "DOUBLE"]:
    return

  conn.exec(sql"PRAGMA foreign_keys = OFF")
  try:
    conn.transaction:
      conn.exec(sql"""
        CREATE TABLE "chats_fractional"(
          chatId INTEGER NOT NULL UNIQUE,
          enabled INTEGER NOT NULL,
          percentage FLOAT NOT NULL,
          premium INTEGER NOT NULL,
          banned INTEGER NOT NULL,
          blockLinks INTEGER NOT NULL,
          blockUsernames INTEGER NOT NULL,
          keepSfw INTEGER NOT NULL,
          markovDisabled INTEGER NOT NULL,
          quotesDisabled INTEGER NOT NULL,
          pollsDisabled INTEGER NOT NULL,
          id INTEGER NOT NULL PRIMARY KEY
        )
      """)
      conn.exec(sql"""
        INSERT INTO "chats_fractional"(
          chatId, enabled, percentage, premium, banned, blockLinks,
          blockUsernames, keepSfw, markovDisabled, quotesDisabled,
          pollsDisabled, id
        )
        SELECT
          chatId, enabled, CAST(percentage AS REAL), premium, banned,
          blockLinks, blockUsernames, keepSfw, markovDisabled,
          quotesDisabled, pollsDisabled, id
        FROM "chats"
      """)
      conn.exec(sql"""DROP TABLE "chats"""")
      conn.exec(sql"""ALTER TABLE "chats_fractional" RENAME TO "chats"""")
  finally:
    conn.exec(sql"PRAGMA foreign_keys = ON")


const DATA_FOLDER* = "data"

proc initDatabase*(name: string = "markov.db"): DbConn =
  result = open(DATA_FOLDER / name, "", "", "")
  result.createTables(User())
  result.createTables(Chat())
  result.createTables(Session(chat: Chat()))
  result.createTables(Message(sender: User(), session: Session(chat: Chat())))
  result.inTransaction"ALTER TABLE sessions ADD owoify INTEGER NOT NULL DEFAULT 0"
  result.inTransaction"ALTER TABLE sessions ADD emojipasta INTEGER NOT NULL DEFAULT 0"
  result.inTransaction"ALTER TABLE sessions ADD caseSensitive INTEGER NOT NULL DEFAULT 1"
  result.inTransaction"ALTER TABLE sessions ADD alwaysReply INTEGER NOT NULL DEFAULT 0"
  result.inTransaction"ALTER TABLE sessions ADD randomReplies INTEGER NOT NULL DEFAULT 0"
  result.inTransaction"ALTER TABLE chats ADD markovDisabled INTEGER NOT NULL DEFAULT 0"
  result.inTransaction"ALTER TABLE chats ADD quotesDisabled INTEGER NOT NULL DEFAULT 0"
  result.inTransaction"ALTER TABLE chats ADD pollsDisabled INTEGER NOT NULL DEFAULT 1"
  result.inTransaction"ALTER TABLE users ADD consented INTEGER NOT NULL DEFAULT 1"
  result.inTransaction"ALTER TABLE sessions ADD learningPaused INTEGER NOT NULL DEFAULT 0"
  result.migrateFractionalPercentages()

proc getUser*(conn: DbConn, userId: int64): User {.gcsafe.} =
  new result
  conn.select(result, "users.userId = ?", userId)

proc getChat*(conn: DbConn, chatId: int64): Chat {.gcsafe.} =
  new result
  conn.select(result, "chats.chatId = ?", chatId)

proc getSession*(conn: DbConn, uuid: string): Session {.gcsafe.} =
  result = Session(chat: Chat())
  conn.select(result, "uuid = ?", uuid)

proc getSessions*(conn: DbConn, chatId: int64): seq[Session] {.gcsafe.} =
  result = @[Session(chat: Chat())]
  conn.select(result, "chatId = ?", chatId)

proc addUser*(conn: DbConn, user: User): User {.gcsafe.} =
  var user = user
  conn.insert user
  return conn.getUser(user.userId)

proc addSession*(conn: DbConn, session: Session): Session {.gcsafe.} =
  var session = session
  session.uuid = $genOid()
  conn.insert session
  return conn.getSession(session.uuid)

proc getSessionsCount*(conn: DbConn, chatId: int64): int64 {.gcsafe.} =
  let query = "SELECT COUNT(*) FROM sessions WHERE chat = (SELECT id FROM chats WHERE chatId = ? LIMIT 1)"
  let params = @[
    DbValue(kind: dvkInt, i: chatId)
  ]
  return get conn.getValue(int64, sql query, params)
  # return conn.count(Session, "chatId = ?", chatId)

proc getOrInsert*(conn: DbConn, chat: Chat, doNotCreateSession: bool = false): Chat {.gcsafe.}

proc getDefaultSession*(conn: DbConn, chatId: int64): Session {.gcsafe.} =
  result = Session(chat: Chat())
  try:
    conn.select(result, "chat.chatId = ? AND isDefault", chatId)
  except NotFoundError:
    if conn.getSessionsCount(chatId) > 0:
      conn.select(result, "chat.chatId = ?", chatId)
      result.isDefault = true
      conn.update(result)
      return

    return conn.addSession(Session(
      name: "default",
      uuid: $genOid(),
      chat: conn.getOrInsert(chat = Chat(chatId: chatId), doNotCreateSession = true),
      isDefault: true,
    ))

proc setDefaultSession*(conn: DbConn, chatId: int64, uuid: string): seq[Session] {.gcsafe.} =
  for session in conn.getSessions(chatId = chatId):
    var session = session
    if session.uuid == uuid:
      session.isDefault = true
      conn.update(session)
    elif session.isDefault:
      session.isDefault = false
      conn.update(session)
    result.add(session)

const DEFAULT_TRIGGER_PERCENTAGE = 30.0#%
proc addChat*(conn: DbConn, chat: Chat, doNotCreateSession: bool = false): Chat =
  var chat = chat
  if chat.percentage == 0.0:
    chat.percentage = if chat.chatId < 0: DEFAULT_TRIGGER_PERCENTAGE
      else: 100.0
  chat.enabled = true # chat.chatId > 0
  conn.insert chat

  result = conn.getChat(chat.chatId)
  
  if not doNotCreateSession:
    discard conn.addSession(Session(
      name: "default",
      uuid: $genOid(),
      chat: result,
      isDefault: true,
    ))

proc getOrInsert*(conn: DbConn, user: User): User {.gcsafe.} =
  try:
    return conn.getUser(user.userId)
  except NotFoundError:
    return conn.addUser(user) 

proc getOrInsert*(conn: DbConn, chat: Chat, doNotCreateSession: bool = false): Chat {.gcsafe.} =
  try:
    return conn.getChat(chat.chatId)
  except NotFoundError:
    return conn.addChat(chat, doNotCreateSession = doNotCreateSession) 

proc getOrInsert*(conn: DbConn, session: Session): Session {.gcsafe.} =
  try:
    return conn.getSession(session.uuid)
  except NotFoundError:
    return conn.addSession(session) 

proc updateOrCreate*(conn: DbConn, user: User): User {.gcsafe.} =
  result = conn.getOrInsert(user)
  var user = user
  user.id = result.id
  conn.update(user)
  result = user

proc updateOrCreate*(conn: DbConn, chat: Chat): Chat {.gcsafe.} =
  result = conn.getOrInsert(chat)
  var chat = chat
  chat.id = result.id
  conn.update(chat)
  result = chat

proc addMessage*(conn: DbConn, message: Message){.gcsafe.}  =
  var message = message
  conn.insert message

proc getLatestMessages*(conn: DbConn, session: Session, count: int = 1500): seq[Message] {.gcsafe.} =
  result = @[Message(sender: User(), session: Session(chat: Chat()))]
  conn.select(result, "uuid = ? AND chatId = ? ORDER BY messages.id DESC LIMIT ?", session.uuid, session.chat.chatId, count)

proc getMessagesCount*(conn: DbConn, session: Session): int64 =
  let query = "SELECT COUNT(*) FROM messages WHERE session = (SELECT id FROM sessions WHERE uuid = ? LIMIT 1)"
  let params = @[
    DbValue(kind: dvkString, s: session.uuid)
  ]
  return get conn.getValue(int64, sql query, params)
  # return conn.count(Session, "chatId = ?", chatId)

proc getUserMessagesCount*(conn: DbConn, session: Session, userId: int64): int64 {.gcsafe.} =
  let query = "SELECT COUNT(*) FROM messages WHERE session = (SELECT id FROM sessions WHERE uuid = ? LIMIT 1) AND sender = (SELECT id FROM users WHERE userId = ?)"
  let params = @[
    DbValue(kind: dvkString, s: session.uuid),
    DbValue(kind: dvkInt, i: userId),
  ]
  return get conn.getValue(int64, sql query, params)
  # return conn.count(Session, "chatId = ?", chatId)

proc deleteMessages*(conn: DbConn, session: Session): int64 {.gcsafe.} =
  result = conn.getMessagesCount(session)
  var query = "DELETE FROM sessions WHERE uuid = ? AND chat = (SELECT id FROM chats WHERE chatId = ? LIMIT 1)"
  var params = @[
    DbValue(kind: dvkString, s: session.uuid),
    DbValue(kind: dvkInt, i: session.chat.chatId),
  ]
  conn.exec(sql query, params)
  conn.exec(sql "DELETE FROM messages WHERE session = ?", DbValue(kind: dvkInt, i: session.id))

proc deleteFromUserInChat*(conn: DbConn, session: Session, userId: int64): int64 {.gcsafe.} =
  result = conn.getUserMessagesCount(session, userId = userId)
  var query = "DELETE FROM messages WHERE session = (SELECT id FROM sessions WHERE uuid = ? LIMIT 1) AND sender = (SELECT id FROM users WHERE userId = ? LIMIT 1)"
  var params = @[
    DbValue(kind: dvkString, s: session.uuid),
    DbValue(kind: dvkInt, i: userId),
  ]
  conn.exec(sql query, params)

proc getTotalUserMessagesCount*(conn: DbConn, userId: int64): int64 {.gcsafe.} =
  let query = "SELECT COUNT(*) FROM messages WHERE sender = (SELECT id FROM users WHERE userId = ? LIMIT 1)"
  let params = @[
    DbValue(kind: dvkInt, i: userId),
  ]
  return get conn.getValue(int64, sql query, params)

proc deleteAllMessagesFromUser*(conn: DbConn, userId: int64): int64 {.gcsafe.} =
  # return count of deleted messages
  let count = conn.getTotalUserMessagesCount(userId)
  var query = "DELETE FROM messages WHERE sender = (SELECT id FROM users WHERE userId = ? LIMIT 1)"
  var params = @[
    DbValue(kind: dvkInt, i: userId),
  ]
  conn.exec(sql query, params)
  return count

proc getBotAdmins*(conn: DbConn): seq[User] {.gcsafe.} =
  result = @[User()]
  conn.select(result, "admin")

proc getBannedUsers*(conn: DbConn): seq[User] {.gcsafe.} =
  result = @[User()]
  conn.select(result, "banned")

proc setAdmin*(conn: DbConn, userId: int64, admin: bool = true): User {.gcsafe.} =
  var user = conn.getOrInsert(User(userId: userId))
  user.admin = admin
  conn.update(user)
  return user

proc setBanned*(conn: DbConn, userId: int64, banned: bool = true): User {.gcsafe.} =
  var user = conn.getOrInsert(User(userId: userId))
  user.banned = banned
  conn.update(user)
  return user

proc setEnabled*(conn: DbConn, chatId: int64, enabled: bool = true): Chat {.gcsafe.} =
  var chat = conn.getOrInsert(Chat(chatId: chatId))
  chat.enabled = enabled
  conn.update(chat)
  return chat

proc setBanned*(conn: DbConn, chatId: int64, banned: bool = true): Chat {.gcsafe.} =
  var chat = conn.getOrInsert(Chat(chatId: chatId))
  chat.banned = banned
  conn.update(chat)
  return chat

proc getCount*(conn: DbConn, model: typedesc): int64 {.gcsafe.} =
  return conn.count(model)

when isMainModule:
  import os
  import std / with

  discard os.tryRemoveFile(DATA_FOLDER / "markov.db")

  let dbconn = initDatabase()
  var user = User(userId: 5001234567)

  with dbconn:
    insert user

  var selected = User()
  dbconn.select(selected, "users.userId = ?", 5001234567)
  echo selected[]

  echo dbconn.getUser(5001234567)[]
  echo dbconn.getUser(1234)[]

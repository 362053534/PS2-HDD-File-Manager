/* Read-only selected-file bridge. No host-file paths enter SMB callbacks.
 * Server callback shape derived from libsmb2's BSD-licensed server example;
 * see Vendor/libsmb2/examples/smb2-server-sync.c and THIRD-PARTY-NOTICES. */
#include "config.h"
#include "APAVirtualFS.h"
#include <smb2.h>
#include <libsmb2.h>
#include <libsmb2-raw.h>
#include <smb2-errors.h>
#include "../../Vendor/libsmb2/include/libsmb2-private.h"
#include <pthread.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <stdio.h>
#include <fnmatch.h>
#define NODE_LIMIT 65536
#define META_LIMIT (16*1024*1024)
#define HANDLE_LIMIT 256
#define READ_LIMIT (1024*1024)
struct node { char *path; const char *name; uint64_t size, source; int directory, live; };
struct handle { uint64_t id; unsigned node, cursor; };
struct client { uint64_t next, last; struct handle h[HANDLE_LIMIT]; };
struct apa_bridge {
    struct smb2_server server;
    pthread_t thread;
    pthread_mutex_t mutex;
    struct node *nodes;
    unsigned count; size_t metadata;
    char username[65], password[129];
    apa_read_callback read; void *opaque;
};
static struct apa_bridge *bridge(struct smb2_server *s) { return s->auth_data; }
static uint64_t file_id(const uint8_t *p) { uint64_t v; memcpy(&v,p,8); return v; }
static void store_id(uint8_t *p,uint64_t v) { memset(p,0,16); memcpy(p,&v,8); }
static struct handle *handle(struct smb2_context *c,const uint8_t *id) {
    struct client *cl = smb2_get_opaque(c); uint64_t v = file_id(id);
    if (!cl || !v) return NULL;
    if(v==UINT64_MAX && (c->hdr.flags & SMB2_FLAGS_RELATED_OPERATIONS)) v=cl->last;
    if(!v) return NULL;
    for(unsigned i=0;i<HANDLE_LIMIT;i++) if(cl->h[i].id==v) return &cl->h[i];
    return NULL;
}
static int error_reply(struct smb2_context *c,uint16_t command,uint32_t status) {
    struct smb2_error_reply e = {0};
    struct smb2_pdu *p = smb2_cmd_error_reply_async(c,&e,command,status,NULL,NULL);
    if(!p) return -ENOMEM;
    smb2_set_pdu_message_id(c,p,smb2_get_last_request_message_id(c)); smb2_queue_pdu(c,p); return 1;
}
static uint32_t attrs(struct node *n) { return n->directory ? SMB2_FILE_ATTRIBUTE_DIRECTORY : SMB2_FILE_ATTRIBUTE_READONLY|SMB2_FILE_ATTRIBUTE_NORMAL; }
static void basic(struct node *n,struct smb2_file_basic_info *s) { s->file_attributes=attrs(n); }
static void standard(struct node *n,struct smb2_file_standard_info *s) {
    s->end_of_file=n->directory?0:n->size; s->allocation_size=s->end_of_file;
    s->number_of_links=1; s->directory=n->directory;
}
static int authorize(struct smb2_server *s,struct smb2_context *c,const char *user,const char *d,const char *w) {
    if(!user || strcmp(user,bridge(s)->username)) return -1;
    smb2_set_user(c,bridge(s)->username); smb2_set_password(c,bridge(s)->password); return 0;
}
static int session(struct smb2_server *s,struct smb2_context *c) { return 0; }
static int destroy(struct smb2_server *s,struct smb2_context *c) { free(smb2_get_opaque(c)); smb2_set_opaque(c,NULL); return 0; }
static int tree(struct smb2_server *s,struct smb2_context *c,struct smb2_tree_connect_request *q,struct smb2_tree_connect_reply *r) {
    if(!q->path) return error_reply(c,SMB2_TREE_CONNECT,SMB2_STATUS_BAD_NETWORK_NAME);
    unsigned chars=q->path_length/2, first=chars;
    while(first && q->path[first-1]!='\\') first--;
    if(!q->path || chars-first!=3 || q->path[first]!='A' || q->path[first+1]!='P' || q->path[first+2]!='A') return error_reply(c,SMB2_TREE_CONNECT,SMB2_STATUS_BAD_NETWORK_NAME);
    r->share_type=SMB2_SHARE_TYPE_DISK; r->maximal_access=0x1200a9; return 0;
}
static int untree(struct smb2_server *s,struct smb2_context *c,const uint32_t id) { return 0; }
static int create(struct smb2_server *s,struct smb2_context *c,struct smb2_create_request *q,struct smb2_create_reply *r) {
    struct apa_bridge *b=bridge(s); struct client *cl=smb2_get_opaque(c);
    cl->last=0; // A failed related CREATE must never reuse the previous file.
    // Never allow create, truncate, delete-on-close, write, EA or security writes.
    if(q->create_disposition!=SMB2_FILE_OPEN || (q->desired_access & 0x500d0156) || (q->create_options & 0x1000))
        return error_reply(c,SMB2_CREATE,SMB2_STATUS_ACCESS_DENIED);
    char path[4096]; const char *p=q->name?q->name:"";
    if(strlen(p)>=sizeof(path)) return error_reply(c,SMB2_CREATE,SMB2_STATUS_OBJECT_NAME_INVALID);
    strcpy(path,p); for(char *a=path;*a;a++) if(*a=='\\') *a='/';
    if(!strcmp(path,".")) path[0]=0;
    pthread_mutex_lock(&b->mutex);
    unsigned i; for(i=0;i<b->count;i++) if(b->nodes[i].live && !strcmp(b->nodes[i].path,path)) break;
    if(i==b->count) { pthread_mutex_unlock(&b->mutex); return error_reply(c,SMB2_CREATE,SMB2_STATUS_OBJECT_NAME_NOT_FOUND); }
    unsigned h; for(h=0;h<HANDLE_LIMIT;h++) if(!cl->h[h].id) break;
    if(h==HANDLE_LIMIT) { pthread_mutex_unlock(&b->mutex); return error_reply(c,SMB2_CREATE,SMB2_STATUS_INSUFFICIENT_RESOURCES); }
    struct node *n=&b->nodes[i]; cl->h[h]=(struct handle){++cl->next,i,0}; cl->last=cl->h[h].id;
    r->file_attributes=attrs(n); r->end_of_file=n->directory?0:n->size; r->allocation_size=r->end_of_file;
    r->create_action=1; store_id(r->file_id,cl->h[h].id);
    pthread_mutex_unlock(&b->mutex); return 0;
}
static int close_file(struct smb2_server *s,struct smb2_context *c,struct smb2_close_request *q,struct smb2_close_reply *r) {
    struct handle *h=handle(c,q->file_id); if(h) memset(h,0,sizeof(*h)); return 0;
}
static int read_file(struct smb2_server *s,struct smb2_context *c,struct smb2_read_request *q,struct smb2_read_reply *r) {
    struct apa_bridge *b=bridge(s); struct handle *h=handle(c,q->file_id);
    if(!h) return error_reply(c,SMB2_READ,SMB2_STATUS_FILE_CLOSED);
    pthread_mutex_lock(&b->mutex); struct node n=b->nodes[h->node]; pthread_mutex_unlock(&b->mutex);
    if(!n.live) return error_reply(c,SMB2_READ,SMB2_STATUS_FILE_INVALID);
    if(n.directory) return error_reply(c,SMB2_READ,SMB2_STATUS_FILE_IS_A_DIRECTORY);
    if(q->length==0) { r->data=NULL; r->data_length=0; return 0; }
    if(q->offset>=n.size) return error_reply(c,SMB2_READ,SMB2_STATUS_END_OF_FILE);
    if(q->length>READ_LIMIT) return error_reply(c,SMB2_READ,SMB2_STATUS_INVALID_PARAMETER);
    size_t queued=0;
    for(struct smb2_context *ctx=smb2_active_contexts();ctx;ctx=ctx->next)
        for(struct smb2_pdu *p=ctx->outqueue;p;p=p->next) queued+=p->out.total_size;
    if(queued>8*1024*1024) return error_reply(c,SMB2_READ,SMB2_STATUS_INSUFFICIENT_RESOURCES);
    uint32_t count=(uint32_t)((n.size-q->offset < q->length)? n.size-q->offset : q->length);
    r->data=malloc(count?count:1); if(!r->data) return -ENOMEM;
    int status=b->read(b->opaque,n.source,q->offset,count,r->data);
    if(status) { free(r->data); r->data=NULL; return error_reply(c,SMB2_READ,SMB2_STATUS_IO_DEVICE_ERROR); }
    r->data_length=count; return 0; // libsmb2 owns and frees the reply buffer.
}
static int write_file(struct smb2_server *s,struct smb2_context *c,struct smb2_write_request *q,struct smb2_write_reply *r) { return error_reply(c,SMB2_WRITE,SMB2_STATUS_ACCESS_DENIED); }
static int set_info(struct smb2_server *s,struct smb2_context *c,struct smb2_set_info_request *q) { return error_reply(c,SMB2_SET_INFO,SMB2_STATUS_ACCESS_DENIED); }
static int flush(struct smb2_server *s,struct smb2_context *c,struct smb2_flush_request *q) { return 0; }
static int lock_file(struct smb2_server *s,struct smb2_context *c,struct smb2_lock_request *q) { return 0; }
static int query(struct smb2_server *s,struct smb2_context *c,struct smb2_query_info_request *q,struct smb2_query_info_reply *r) {
    struct apa_bridge *b=bridge(s); struct handle *h=handle(c,q->file_id);
    if(!h) return error_reply(c,SMB2_QUERY_INFO,SMB2_STATUS_FILE_CLOSED);
    pthread_mutex_lock(&b->mutex); struct node n=b->nodes[h->node]; pthread_mutex_unlock(&b->mutex);
    void *data=NULL; size_t length=0;
    if(q->info_type==SMB2_0_INFO_FILE) switch(q->file_info_class) {
        case SMB2_FILE_BASIC_INFORMATION: { struct smb2_file_basic_info *v=calloc(1,sizeof(*v)); if(!v) return -ENOMEM; basic(&n,v); data=v; length=sizeof(*v); break; }
        case SMB2_FILE_STANDARD_INFORMATION: { struct smb2_file_standard_info *v=calloc(1,sizeof(*v)); if(!v) return -ENOMEM; standard(&n,v); data=v; length=sizeof(*v); break; }
        case SMB2_FILE_ALL_INFORMATION: { struct smb2_file_all_info *v=calloc(1,sizeof(*v)); if(!v) return -ENOMEM; basic(&n,&v->basic); standard(&n,&v->standard); v->index_number=h->node+1; v->access_flags=0x1200a9; v->name=(uint8_t *)n.name; data=v; length=sizeof(*v); break; }
        case SMB2_FILE_STREAM_INFORMATION: { struct smb2_file_stream_info *v=calloc(1,sizeof(*v)); if(!v) return -ENOMEM; v->stream_name="::$DATA"; v->stream_size=n.directory?0:n.size; v->stream_allocation_size=v->stream_size; data=v; length=sizeof(*v); break; }
        case SMB2_FILE_NETWORK_OPEN_INFORMATION: { struct smb2_file_network_open_info *v=calloc(1,sizeof(*v)); if(!v) return -ENOMEM; v->file_attributes=attrs(&n); v->end_of_file=n.directory?0:n.size; v->allocation_size=v->end_of_file; data=v; length=sizeof(*v); break; }
    }
    if(q->info_type==SMB2_0_INFO_FILESYSTEM) switch(q->file_info_class) {
        case SMB2_FILE_FS_SIZE_INFORMATION: { struct smb2_file_fs_size_info *v=calloc(1,sizeof(*v)); if(!v) return -ENOMEM; v->total_allocation_units=1ULL<<32; v->sectors_per_allocation_unit=8; v->bytes_per_sector=512; data=v; length=sizeof(*v); break; }
        case SMB2_FILE_FS_DEVICE_INFORMATION: { struct smb2_file_fs_device_info *v=calloc(1,sizeof(*v)); if(!v) return -ENOMEM; v->device_type=FILE_DEVICE_DISK; data=v; length=sizeof(*v); break; }
        case SMB2_FILE_FS_ATTRIBUTE_INFORMATION: { struct smb2_file_fs_attribute_info *v=calloc(1,sizeof(*v)); if(!v) return -ENOMEM; v->filesystem_attributes=0x40002; v->maximum_component_name_length=255; v->filesystem_name=(uint8_t *)"APA"; v->filesystem_name_length=3; data=v; length=sizeof(*v); break; }
    }
    if(!data) return error_reply(c,SMB2_QUERY_INFO,SMB2_STATUS_NOT_SUPPORTED);
    r->output_buffer=data; r->output_buffer_length=(uint32_t)length;
    struct smb2_pdu *p=smb2_cmd_query_info_reply_async(c,q,r,NULL,NULL); free(data);
    if(!p) return -ENOMEM;
    smb2_set_pdu_message_id(c,p,smb2_get_last_request_message_id(c)); smb2_queue_pdu(c,p); return 1;
}
static int directory(struct smb2_server *s,struct smb2_context *c,struct smb2_query_directory_request *q,struct smb2_query_directory_reply *r) {
    struct apa_bridge *b=bridge(s); struct handle *h=handle(c,q->file_id);
    if(!h) return error_reply(c,SMB2_QUERY_DIRECTORY,SMB2_STATUS_FILE_CLOSED);
    if(q->file_information_class!=SMB2_FILE_ID_BOTH_DIRECTORY_INFORMATION)
        return error_reply(c,SMB2_QUERY_DIRECTORY,SMB2_STATUS_NOT_SUPPORTED);
    pthread_mutex_lock(&b->mutex);
    if(q->flags & (SMB2_RESTART_SCANS|SMB2_REOPEN)) h->cursor=0;
    struct node *parent=&b->nodes[h->node];
    size_t prefix=strlen(parent->path), max= q->output_buffer_length < 65536 ? q->output_buffer_length : 65536;
    size_t stride=(sizeof(struct smb2_fileidbothdirectoryinformation)+7)&~7;
    uint8_t *data=calloc(1,max?max:1);
    if(!data) { pthread_mutex_unlock(&b->mutex); return -ENOMEM; }
    size_t used=0, wire_used=0;
    for(unsigned i=h->cursor;i<b->count;i++) {
        struct node *n=&b->nodes[i]; const char *name=n->path;
        if(!n->live || i==h->node) { h->cursor=i+1; continue; }
        if(prefix) { if(strncmp(name,parent->path,prefix)||name[prefix]!='/') { h->cursor=i+1; continue; } name+=prefix+1; }
        if(q->name && *q->name && fnmatch(q->name,name,FNM_CASEFOLD)!=0) { h->cursor=i+1; continue; }
        if(!*name || strchr(name,'/')) { h->cursor=i+1; continue; }
        struct smb2_utf16 *utf=smb2_utf8_to_utf16(name); if(!utf) { free(data); pthread_mutex_unlock(&b->mutex); return -ENOMEM; }
        size_t encoded=(104+2*utf->len+7)&~7;
        // Encoder expands this array into the wire layout including names.
        if(wire_used+encoded>max || used+stride>max) { free(utf); break; }
        struct smb2_fileidbothdirectoryinformation *v=(void *)(data+(used/stride)*stride);
        v->file_index=i; v->file_id=i+1; v->file_attributes=attrs(n); v->end_of_file=n->directory?0:n->size;
        v->allocation_size=v->end_of_file; v->name=n->name; v->file_name_length=utf->len*2;
        free(utf); used+=stride; wire_used+=encoded; h->cursor=i+1;
        if(q->flags & SMB2_RETURN_SINGLE_ENTRY) break;
    }
    pthread_mutex_unlock(&b->mutex);
    if(!used) { free(data); return error_reply(c,SMB2_QUERY_DIRECTORY,SMB2_STATUS_NO_MORE_FILES); }
    r->output_buffer=data; r->output_buffer_length=(uint32_t)used;
    struct smb2_pdu *p=smb2_cmd_query_directory_reply_async(c,q,r,NULL,NULL); free(data);
    if(!p) return -ENOMEM;
    smb2_set_pdu_message_id(c,p,smb2_get_last_request_message_id(c)); smb2_queue_pdu(c,p); return 1;
}
static int ioctl_file(struct smb2_server *s,struct smb2_context *c,struct smb2_ioctl_request *q,struct smb2_ioctl_reply *r) {
    if(q->ctl_code==SMB2_FSCTL_VALIDATE_NEGOTIATE_INFO) { r->ctl_code=q->ctl_code; memcpy(r->file_id,q->file_id,16); return 0; }
    return error_reply(c,SMB2_IOCTL,SMB2_STATUS_NOT_SUPPORTED);
}
static struct smb2_server_request_handlers handlers={
    .destruction_event=destroy,.authorize_user=authorize,.session_established=session,.logoff_cmd=session,
    .tree_connect_cmd=tree,.tree_disconnect_cmd=untree,.create_cmd=create,.close_cmd=close_file,
    .flush_cmd=flush,.read_cmd=read_file,.write_cmd=write_file,.lock_cmd=lock_file,.ioctl_cmd=ioctl_file,
    .cancel_cmd=session,.echo_cmd=session,.query_directory_cmd=directory,.query_info_cmd=query,.set_info_cmd=set_info
};
static void connected(struct smb2_context *c,void *opaque) {
    struct client *cl=calloc(1,sizeof(*cl));
    if(!cl) { smb2_close_context(c); return; }
    smb2_set_opaque(c,cl); smb2_set_version(c,SMB2_VERSION_ANY); smb2_set_authentication(c,SMB2_SEC_NTLMSSP);
}
static void *serve(void *opaque) { struct apa_bridge *b=opaque; smb2_serve_port(&b->server,4,connected,b); return NULL; }
apa_bridge *apa_bridge_start(const char *username,const char *password,apa_read_callback read,void *opaque) {
    if(!username || strlen(username)>64 || !password || strlen(password)>128 || !read) return NULL;
    struct apa_bridge *b=calloc(1,sizeof(*b)); if(!b) return NULL;
    b->nodes=calloc(NODE_LIMIT,sizeof(*b->nodes)); if(!b->nodes) { free(b); return NULL; }
    pthread_mutex_init(&b->mutex,NULL); strcpy(b->username,username); strcpy(b->password,password); b->read=read; b->opaque=opaque;
    arc4random_buf(b->server.guid,sizeof(b->server.guid));
    b->server.handlers=&handlers; b->server.auth_data=b; b->server.signing_enabled=1; b->server.allow_anonymous=0;
    b->server.max_transact_size=65536; b->server.max_read_size=READ_LIMIT; b->server.max_write_size=65536;
    // libsmb2 binds port zero atomically; report the real port after listener readiness.
    if(apa_bridge_add(b,"",0,1,0) || pthread_create(&b->thread,NULL,serve,b)) { free(b->nodes); free(b); return NULL; }
    for(unsigned i=0;i<500;i++) { if(b->server.listener_ready) return b; usleep(10000); }
    apa_bridge_stop(b); return NULL;
}
uint16_t apa_bridge_port(apa_bridge *b) {
    struct sockaddr_in a; socklen_t length=sizeof(a);
    if(!b || getsockname(b->server.fd,(void *)&a,&length)) return 0;
    return ntohs(a.sin_port);
}
int apa_bridge_add(apa_bridge *b,const char *path,uint64_t size,int directory,uint64_t source_id) {
    if(!b || !path || strlen(path)>4095) return EINVAL;
    pthread_mutex_lock(&b->mutex); size_t length=strlen(path)+1;
    if(b->count>=NODE_LIMIT || b->metadata+length>META_LIMIT) { pthread_mutex_unlock(&b->mutex); return ENOSPC; }
    char *p=strdup(path); if(!p) { pthread_mutex_unlock(&b->mutex); return ENOMEM; }
    const char *name=strrchr(p,'/'); b->nodes[b->count++]=(struct node){p,name?name+1:p,size,source_id,directory,1}; b->metadata+=length;
    pthread_mutex_unlock(&b->mutex); return 0;
}
void apa_bridge_revoke(apa_bridge *b) {
    if(!b) return;
    pthread_mutex_lock(&b->mutex); for(unsigned i=1;i<b->count;i++) b->nodes[i].live=0; pthread_mutex_unlock(&b->mutex);
}
void apa_bridge_stop(apa_bridge *b) {
    if(!b) return;
    b->server.stop_requested=1; pthread_join(b->thread,NULL);
    for(unsigned i=0;i<b->count;i++) free(b->nodes[i].path);
    free(b->nodes); pthread_mutex_destroy(&b->mutex); memset(b->password,0,sizeof(b->password)); free(b);
}

int apa_bridge_capacity(apa_bridge *b,unsigned nodes,size_t bytes) {
    if(!b) return EINVAL;
    pthread_mutex_lock(&b->mutex);
    int result=nodes <= NODE_LIMIT-b->count && bytes <= META_LIMIT-b->metadata ? 0:ENOSPC;
    pthread_mutex_unlock(&b->mutex); return result;
}

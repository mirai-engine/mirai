package upgrade

import "core:mem"
import "mirai:asset"

FRACTURE_KIND :: asset.Fourcc(u32('F')|u32('R')<<8|u32('A')<<16|u32('C')<<24)

// The strength of a bond of version 5 (m/s) for one of version 4 (N s per m2
// of shared face): the default of 500 is the default of 8.
FRACTURE_4_STRENGTH :: f32(8)/500

// .fracture 4 to 5: the pieces no longer fall into a hierarchy of clusters,
// whose tables (clusters, cluster_hulls, cluster_points) and the cluster of
// each piece go, and the strength of a bond is a speed change, mass apart:
// what it was times FRACTURE_4_STRENGTH, a zero still taking the
// Destructible's.
@(private)
fracture_4 :: proc(doc:^asset.Document,c:^Context) -> asset.Error {
    Fracture_Piece :: struct {
        first_vertex,vertex_count,first_index,index_count:u32,
        anchor:bool,
    }
    Fracture_Connection :: struct {a,b:u32,area,strength:f32}

    for name in ([3]string{"clusters","cluster_hulls","cluster_points"}) {
        if table,found:=asset.document_table(doc,name);found {asset.document_table_remove(doc,table)}
    }
    if table,found:=asset.document_table(doc,"pieces");found {
        if len(doc.tables[table].columns)!=1 {return .Invalid}
        asset.document_column_convert(doc,c.types,table,0,Fracture_Piece) or_return
    }
    if table,found:=asset.document_table(doc,"connections");found {
        if len(doc.tables[table].columns)!=1 {return .Invalid}
        asset.document_column_convert(doc,c.types,table,0,Fracture_Connection) or_return
        connections:=mem.slice_data_cast([]Fracture_Connection,doc.tables[table].columns[0].data)
        for &connection in connections[:doc.tables[table].rows] {connection.strength*=FRACTURE_4_STRENGTH}
    }
    return .None
}
